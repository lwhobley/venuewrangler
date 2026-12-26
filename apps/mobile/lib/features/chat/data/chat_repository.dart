import 'dart:async';

import 'package:supabase_flutter/supabase_flutter.dart';

import '../../../core/errors/app_error.dart';
import '../../../core/errors/unapplied_update.dart';
import '../../../core/network/paged_rows.dart';
import '../../../core/network/retry_created_row.dart';
import '../domain/chat_contact.dart';
import '../domain/chat_message.dart';
import '../domain/conversation.dart';

/// How many messages a thread opens with, and how many more each "load older" adds.
const int kChatPageSize = 50;

abstract class ChatRepository {
  /// Emits when a message in the conversation changes, and each time the live channel
  /// (re)connects: changes made while it was down, such as with the app in the background, are
  /// not replayed, so the caller has to fetch again.
  Stream<void> watchMessages(String conversationId);
  Future<List<Conversation>> getConversations({required String venueId});

  /// The newest [limit] messages, oldest first.
  Future<List<ChatMessage>> getMessages({
    required String conversationId,
    int limit = kChatPageSize,
  });

  /// A retry with the same [requestId] returns the message already saved under it instead of
  /// posting it again.
  Future<ChatMessage> sendMessage({
    String? requestId,
    required String conversationId,
    required String text,
    String? attachmentPath,
  });
  Future<void> deleteMessage({required String messageId});
  Future<void> markConversationRead({required String conversationId});
  Future<String> createOrGetDm({
    required String venueId,
    required String targetUserId,
  });

  /// People in the venue the signed-in user can message (excludes the user).
  Future<List<ChatContact>> fetchContacts({required String venueId});

  /// For each direct-message conversation, the other participant's user id.
  Future<Map<String, String>> fetchDmPeers({
    required List<String> conversationIds,
  });
}

class SupabaseChatRepository implements ChatRepository {
  SupabaseChatRepository(this._client);

  final SupabaseClient _client;

  @override
  Stream<void> watchMessages(String conversationId) {
    late final RealtimeChannel channel;
    late final StreamController<void> controller;
    controller = StreamController<void>(
      onListen: () {
        channel = _client
            .channel(
              'messages:$conversationId:${DateTime.now().microsecondsSinceEpoch}',
            )
            .onPostgresChanges(
              event: PostgresChangeEvent.all,
              schema: 'public',
              table: 'messages',
              filter: PostgresChangeFilter(
                type: PostgresChangeFilterType.eq,
                column: 'conversation_id',
                value: conversationId,
              ),
              callback: (_) {
                if (!controller.isClosed) controller.add(null);
              },
            )
            .subscribe((status, _) {
          if (status == RealtimeSubscribeStatus.subscribed &&
              !controller.isClosed) {
            controller.add(null);
          }
        });
      },
      onCancel: () async {
        await _client.removeChannel(channel);
        if (!controller.isClosed) await controller.close();
      },
    );
    return controller.stream;
  }

  @override
  Future<List<Conversation>> getConversations({required String venueId}) async {
    final rows = await fetchAllRows(
      (from, to) => _client
          .from('conversations')
          .select()
          .eq('venue_id', venueId)
          .order('last_message_at', ascending: false, nullsFirst: false)
          .order('id')
          .range(from, to),
    );

    return rows.map(Conversation.fromJson).toList();
  }

  @override
  Future<List<ChatMessage>> getMessages({
    required String conversationId,
    int limit = kChatPageSize,
  }) async {
    // In parts: the API returns at most 1,000 rows at a time.
    const partSize = 500;
    final rows = <Map<String, dynamic>>[];
    while (rows.length < limit) {
      final from = rows.length;
      final to = from + partSize < limit ? from + partSize : limit;
      final part = await _client
          .from('messages')
          .select()
          .eq('conversation_id', conversationId)
          .order('created_at', ascending: false)
          .order('id')
          .range(from, to - 1);
      rows.addAll(part);
      if (part.length < to - from) break;
    }
    return rows.reversed.map(ChatMessage.fromJson).toList();
  }

  @override
  Future<ChatMessage> sendMessage({
    String? requestId,
    required String conversationId,
    required String text,
    String? attachmentPath,
  }) async {
    final userId = _client.auth.currentUser?.id;
    if (userId == null) {
      throw const AuthError('Your session has expired. Please sign in again.');
    }
    final conv = await _client
        .from('conversations')
        .select('venue_id, organization_id')
        .eq('id', conversationId)
        .single();

    // The duplicate check compares every value sent, so a row already saved under this id
    // counts only when it is this sender's message in this conversation.
    final response = await createVenueRow(
      _client,
      'messages',
      {
        'conversation_id': conversationId,
        'venue_id': conv['venue_id'],
        'organization_id': conv['organization_id'],
        'sender_id': userId,
        'text': text,
        if (attachmentPath != null) 'attachment_path': attachmentPath,
      },
      requestId: requestId,
    );

    return ChatMessage.fromJson(response);
  }

  @override
  Future<void> deleteMessage({required String messageId}) async {
    final row = await _client
        .from('messages')
        .delete()
        .eq('id', messageId)
        .select('id')
        .maybeSingle();
    if (row == null) {
      await throwForUnappliedUpdate(
        rowExists: () => rowExistsById(_client, 'messages', messageId),
        denialMessage: 'Message deletion was not applied',
      );
    }
  }

  @override
  Future<void> markConversationRead({required String conversationId}) async {
    final userId = _client.auth.currentUser?.id;
    if (userId == null) return;

    final conv = await _client
        .from('conversations')
        .select('venue_id, organization_id')
        .eq('id', conversationId)
        .single();

    await _client.from('conversation_reads').upsert(
      {
        'conversation_id': conversationId,
        'venue_id': conv['venue_id'],
        'organization_id': conv['organization_id'],
        'user_id': userId,
        'read_at': DateTime.now().toUtc().toIso8601String(),
      },
      onConflict: 'conversation_id,user_id',
    );
  }

  @override
  Future<String> createOrGetDm({
    required String venueId,
    required String targetUserId,
  }) async {
    final result = await _client.rpc(
      'create_or_get_dm',
      params: {'p_venue_id': venueId, 'p_target_user_id': targetUserId},
    );
    return result as String;
  }

  @override
  Future<List<ChatContact>> fetchContacts({required String venueId}) async {
    final rows = await _client.rpc(
      'chat_contacts',
      params: {'p_venue_id': venueId},
    ) as List<dynamic>;
    return rows
        .cast<Map<String, dynamic>>()
        .map(ChatContact.fromJson)
        .toList(growable: false);
  }

  @override
  Future<Map<String, String>> fetchDmPeers({
    required List<String> conversationIds,
  }) async {
    final userId = _client.auth.currentUser?.id;
    if (userId == null || conversationIds.isEmpty) return const {};
    final rows = await _client
        .from('conversation_members')
        .select('conversation_id, user_id')
        .inFilter('conversation_id', conversationIds)
        .neq('user_id', userId);
    return {
      for (final row in rows)
        row['conversation_id'] as String: row['user_id'] as String,
    };
  }
}
