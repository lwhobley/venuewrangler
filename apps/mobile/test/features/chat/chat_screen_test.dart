import 'dart:async';

import 'package:venuewrangler_mobile/core/auth/auth_providers.dart';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:venuewrangler_mobile/features/chat/application/chat_providers.dart';
import 'package:venuewrangler_mobile/features/chat/data/chat_repository.dart';
import 'package:venuewrangler_mobile/features/chat/domain/chat_contact.dart';
import 'package:venuewrangler_mobile/features/chat/domain/chat_message.dart';
import 'package:venuewrangler_mobile/features/chat/domain/conversation.dart';
import 'package:venuewrangler_mobile/features/chat/presentation/chat_screen.dart';
import 'package:venuewrangler_mobile/features/venues/application/venues_providers.dart';
import 'package:venuewrangler_mobile/features/venues/domain/venue.dart';

class _FakeChatRepository implements ChatRepository {
  _FakeChatRepository({
    List<Conversation>? initialConversations,
    List<ChatMessage>? initialMessages,
    this.contacts = const [],
    this.dmPeers = const {},
  })  : conversations = initialConversations ?? [],
        messages = initialMessages ?? [];

  final List<Conversation> conversations;
  final List<ChatMessage> messages;
  final List<ChatContact> contacts;
  final Map<String, String> dmPeers;
  String? dmStartedWith;
  bool sendMessageCalled = false;
  String? lastSentText;
  final sentRequestIds = <String?>[];

  /// Thrown by [sendMessage] when set, after the attempt is recorded.
  Object? sendError;
  final List<String> markedReadConversationIds = [];

  @override
  Stream<void> watchMessages(String conversationId) => const Stream.empty();

  @override
  Future<List<Conversation>> getConversations({
    required String venueId,
  }) async =>
      conversations;

  @override
  Future<List<ChatMessage>> getMessages({
    required String conversationId,
    int limit = 50,
  }) async =>
      messages.where((m) => m.conversationId == conversationId).toList();

  @override
  Future<ChatMessage> sendMessage({
    String? requestId,
    required String conversationId,
    required String text,
    String? attachmentPath,
  }) async {
    sendMessageCalled = true;
    lastSentText = text;
    sentRequestIds.add(requestId);
    if (sendError != null) throw sendError!;
    final msg = ChatMessage(
      id: 'msg-new-1',
      organizationId: 'org-1',
      venueId: 'venue-1',
      conversationId: conversationId,
      text: text,
      attachmentPath: attachmentPath,
      createdAt: DateTime.now(),
      updatedAt: DateTime.now(),
    );
    messages.add(msg);
    return msg;
  }

  @override
  Future<void> deleteMessage({required String messageId}) async {
    messages.removeWhere((m) => m.id == messageId);
  }

  @override
  Future<void> markConversationRead({required String conversationId}) async {
    markedReadConversationIds.add(conversationId);
  }

  @override
  Future<String> createOrGetDm({
    required String venueId,
    required String targetUserId,
  }) async {
    dmStartedWith = targetUserId;
    return 'conv-dm-1';
  }

  @override
  Future<List<ChatContact>> fetchContacts({required String venueId}) async =>
      contacts;

  @override
  Future<Map<String, String>> fetchDmPeers({
    required List<String> conversationIds,
  }) async =>
      dmPeers;
}

void main() {
  final testVenue = Venue(
    id: 'venue-1',
    organizationId: 'org-1',
    name: 'Venue 1',
    createdAt: DateTime.now(),
  );

  testWidgets('renders empty state when no conversations exist', (
    tester,
  ) async {
    final fakeRepo = _FakeChatRepository(initialConversations: []);

    await tester.pumpWidget(
      ProviderScope(
        overrides: [
          currentUserIdProvider.overrideWithValue('user-1'),
          activeVenueProvider.overrideWith((ref) => testVenue),
          chatRepositoryProvider.overrideWithValue(fakeRepo),
        ],
        child: const MaterialApp(home: ChatScreen()),
      ),
    );

    await tester.pumpAndSettle();

    expect(find.text('Team Chat'), findsOneWidget);
    expect(
      find.text('No conversations yet. Tap New message to start one.'),
      findsOneWidget,
    );
  });

  testWidgets('renders conversation list, opens thread and sends message', (
    tester,
  ) async {
    final fakeRepo = _FakeChatRepository(
      initialConversations: [
        Conversation(
          id: 'conv-1',
          organizationId: 'org-1',
          venueId: 'venue-1',
          type: 'all_staff',
          name: 'All Staff Announcement',
          lastMessageText: 'Shift meeting at 4 PM',
          createdAt: DateTime.now(),
          updatedAt: DateTime.now(),
        ),
      ],
      initialMessages: [
        ChatMessage(
          id: 'msg-1',
          organizationId: 'org-1',
          venueId: 'venue-1',
          conversationId: 'conv-1',
          text: 'Shift meeting at 4 PM',
          createdAt: DateTime.now(),
          updatedAt: DateTime.now(),
        ),
      ],
    );

    await tester.pumpWidget(
      ProviderScope(
        overrides: [
          currentUserIdProvider.overrideWithValue('user-1'),
          activeVenueProvider.overrideWith((ref) => testVenue),
          chatRepositoryProvider.overrideWithValue(fakeRepo),
        ],
        child: const MaterialApp(home: ChatScreen()),
      ),
    );

    await tester.pumpAndSettle();

    expect(find.text('All Staff Announcement'), findsOneWidget);
    expect(find.text('Shift meeting at 4 PM'), findsOneWidget);

    // Tap to open conversation
    await tester.tap(find.text('All Staff Announcement'));
    await tester.pumpAndSettle();

    expect(find.text('Conversation'), findsOneWidget);
    expect(find.text('Shift meeting at 4 PM'), findsOneWidget);
    expect(fakeRepo.markedReadConversationIds, contains('conv-1'));

    // Enter and send message
    await tester.enterText(find.byType(TextField), 'I will be there!');
    await tester.tap(find.byIcon(Icons.send));
    await tester.pumpAndSettle();

    expect(fakeRepo.sendMessageCalled, isTrue);
    expect(fakeRepo.lastSentText, 'I will be there!');
  });

  testWidgets('New message lists the team and opens a direct message', (
    tester,
  ) async {
    final fakeRepo = _FakeChatRepository(
      contacts: const [
        ChatContact(userId: 'user-mia', displayName: 'Mia Manager'),
        ChatContact(userId: 'user-unnamed'),
      ],
    );

    await tester.pumpWidget(
      ProviderScope(
        overrides: [
          currentUserIdProvider.overrideWithValue('user-1'),
          activeVenueProvider.overrideWith((ref) => testVenue),
          chatRepositoryProvider.overrideWithValue(fakeRepo),
        ],
        child: const MaterialApp(home: ChatScreen()),
      ),
    );
    await tester.pumpAndSettle();

    await tester.tap(find.text('New message'));
    await tester.pumpAndSettle();

    expect(find.text('Mia Manager'), findsOneWidget);
    expect(find.text('Team member'), findsOneWidget);

    await tester.tap(find.text('Mia Manager'));
    await tester.pumpAndSettle();

    expect(fakeRepo.dmStartedWith, 'user-mia');
    expect(find.text('Conversation'), findsOneWidget);
  });

  testWidgets('a direct message is labelled with the other person', (
    tester,
  ) async {
    final fakeRepo = _FakeChatRepository(
      initialConversations: [
        Conversation(
          id: 'conv-dm-1',
          organizationId: 'org-1',
          venueId: 'venue-1',
          createdAt: DateTime.now(),
          updatedAt: DateTime.now(),
        ),
      ],
      contacts: const [
        ChatContact(userId: 'user-mia', displayName: 'Mia Manager'),
      ],
      dmPeers: const {'conv-dm-1': 'user-mia'},
    );

    await tester.pumpWidget(
      ProviderScope(
        overrides: [
          currentUserIdProvider.overrideWithValue('user-1'),
          activeVenueProvider.overrideWith((ref) => testVenue),
          chatRepositoryProvider.overrideWithValue(fakeRepo),
        ],
        child: const MaterialApp(home: ChatScreen()),
      ),
    );
    await tester.pumpAndSettle();

    expect(find.text('Mia Manager'), findsOneWidget);
    expect(find.text('Direct Message'), findsNothing);
  });

  testWidgets(
      'resending a draft after a failure reuses its request ID; the next '
      'message gets a new one', (tester) async {
    final fakeRepo = _FakeChatRepository(
      initialConversations: [
        Conversation(
          id: 'conv-1',
          organizationId: 'org-1',
          venueId: 'venue-1',
          type: 'all_staff',
          name: 'All Staff',
          createdAt: DateTime(2026),
          updatedAt: DateTime(2026),
        ),
      ],
    )..sendError = TimeoutException('Response lost');
    await tester.pumpWidget(
      ProviderScope(
        overrides: [
          currentUserIdProvider.overrideWithValue('user-1'),
          activeVenueProvider.overrideWith((ref) => testVenue),
          chatRepositoryProvider.overrideWithValue(fakeRepo),
        ],
        child: const MaterialApp(home: ChatScreen()),
      ),
    );
    await tester.pumpAndSettle();
    await tester.tap(find.text('All Staff'));
    await tester.pumpAndSettle();

    await tester.enterText(find.byType(TextField), 'On my way');
    await tester.tap(find.byIcon(Icons.send));
    await tester.pumpAndSettle();
    // The draft is kept, so sending it again is the same request.
    expect(find.text('Message not sent. Please try again.'), findsOneWidget);
    expect(find.widgetWithText(TextField, 'On my way'), findsOneWidget);

    // The error message covers the send button until it is dismissed.
    Future<void> clearSnackBars() async {
      tester
          .state<ScaffoldMessengerState>(find.byType(ScaffoldMessenger))
          .clearSnackBars();
      await tester.pumpAndSettle();
    }

    await clearSnackBars();
    fakeRepo.sendError = null;
    await tester.tap(find.byIcon(Icons.send));
    await tester.pumpAndSettle();
    expect(fakeRepo.sentRequestIds, hasLength(2));
    expect(fakeRepo.sentRequestIds.first, isNotNull);
    expect(fakeRepo.sentRequestIds.last, fakeRepo.sentRequestIds.first);

    // Sent: the same words typed again are a new message.
    await tester.enterText(find.byType(TextField), 'On my way');
    await tester.tap(find.byIcon(Icons.send));
    await tester.pumpAndSettle();
    expect(fakeRepo.sentRequestIds, hasLength(3));
    expect(fakeRepo.sentRequestIds.last, isNotNull);
    expect(
      fakeRepo.sentRequestIds.last,
      isNot(fakeRepo.sentRequestIds.first),
    );

    // A draft rewritten after a failure is a different message too.
    fakeRepo.sendError = TimeoutException('Response lost');
    await tester.enterText(find.byType(TextField), 'Running late');
    await tester.tap(find.byIcon(Icons.send));
    await tester.pumpAndSettle();
    await clearSnackBars();
    await tester.enterText(find.byType(TextField), 'Running very late');
    await tester.tap(find.byIcon(Icons.send));
    await tester.pumpAndSettle();
    expect(fakeRepo.sentRequestIds, hasLength(5));
    expect(fakeRepo.sentRequestIds[4], isNot(fakeRepo.sentRequestIds[3]));
  });
  testWidgets('a long thread opens on its newest message', (tester) async {
    final fakeRepo = _FakeChatRepository(
      initialConversations: [
        Conversation(
          id: 'conv-1',
          organizationId: 'org-1',
          venueId: 'venue-1',
          type: 'all_staff',
          name: 'All Staff',
          createdAt: DateTime(2026),
          updatedAt: DateTime(2026),
        ),
      ],
      // Oldest first, as the repository returns them.
      initialMessages: [
        for (var i = 0; i < 30; i++)
          ChatMessage(
            id: 'msg-$i',
            organizationId: 'org-1',
            venueId: 'venue-1',
            conversationId: 'conv-1',
            text: 'message $i',
            createdAt: DateTime(2026, 1, 1, 12, i),
            updatedAt: DateTime(2026, 1, 1, 12, i),
          ),
      ],
    );
    await tester.pumpWidget(
      ProviderScope(
        overrides: [
          currentUserIdProvider.overrideWithValue('user-1'),
          activeVenueProvider.overrideWith((ref) => testVenue),
          chatRepositoryProvider.overrideWithValue(fakeRepo),
        ],
        child: const MaterialApp(home: ChatScreen()),
      ),
    );
    await tester.pumpAndSettle();
    await tester.tap(find.text('All Staff'));
    await tester.pumpAndSettle();

    expect(find.text('message 29'), findsOneWidget);
    expect(find.text('message 0'), findsNothing);
    // Still in conversation order: the newest is the lowest on screen.
    expect(
      tester.getTopLeft(find.text('message 28')).dy,
      lessThan(tester.getTopLeft(find.text('message 29')).dy),
    );

    // A sent message appears in view without scrolling.
    await tester.enterText(find.byType(TextField), 'On my way');
    await tester.tap(find.byIcon(Icons.send));
    await tester.pumpAndSettle();
    expect(find.text('On my way'), findsOneWidget);
  });
}
