import 'package:flutter_riverpod/flutter_riverpod.dart';
import '../../../core/network/supabase_providers.dart';
import '../../venues/application/venues_providers.dart';
import '../data/chat_repository.dart';
import '../domain/chat_contact.dart';
import '../domain/chat_message.dart';
import '../domain/conversation.dart';

final chatRepositoryProvider = Provider<ChatRepository>((ref) {
  final client = ref.watch(supabaseClientProvider);
  return SupabaseChatRepository(client);
});

final conversationsListProvider =
    FutureProvider.autoDispose<List<Conversation>>((ref) async {
  final activeVenue = ref.watch(activeVenueProvider);
  if (activeVenue == null) return [];

  final repo = ref.watch(chatRepositoryProvider);
  final conversations = await repo.getConversations(venueId: activeVenue.id);

  // Label each direct message with the other person's name. Best effort: if the names can't
  // be loaded the list still shows, with the generic label.
  final dmIds = [
    for (final c in conversations)
      if (c.type == 'dm') c.id,
  ];
  if (dmIds.isEmpty) return conversations;
  try {
    final peers = await repo.fetchDmPeers(conversationIds: dmIds);
    final contacts = await repo.fetchContacts(venueId: activeVenue.id);
    final names = {for (final c in contacts) c.userId: c.label};
    return [
      for (final c in conversations)
        c.type == 'dm' && peers[c.id] != null
            ? c.withPeerName(names[peers[c.id]] ?? 'Former team member')
            : c,
    ];
  } catch (_) {
    return conversations;
  }
});

final chatContactsProvider =
    FutureProvider.autoDispose<List<ChatContact>>((ref) async {
  final activeVenue = ref.watch(activeVenueProvider);
  if (activeVenue == null) return [];
  return ref
      .watch(chatRepositoryProvider)
      .fetchContacts(venueId: activeVenue.id);
});

/// The open thread. Watching the active venue's id resets it to null whenever the venue
/// changes, so a venue switch never keeps showing the previous venue's conversation.
final activeConversationIdProvider = StateProvider.autoDispose<String?>((ref) {
  ref.watch(activeVenueProvider.select((venue) => venue?.id));
  return null;
});

/// The loaded part of a thread, oldest first; [hasOlder] when the server has more before it.
typedef ChatThread = ({List<ChatMessage> messages, bool hasOlder});

final conversationMessagesProvider = AsyncNotifierProvider.autoDispose
    .family<ConversationMessages, ChatThread, String>(ConversationMessages.new);

/// The newest messages of one conversation. The part already loaded is kept when the thread
/// refreshes, so scrolling back is not undone by a new message.
class ConversationMessages
    extends AutoDisposeFamilyAsyncNotifier<ChatThread, String> {
  int _limit = kChatPageSize;

  /// Identifies the current build; null once it is out of date or the thread is closed.
  Object? _run;

  @override
  Future<ChatThread> build(String conversationId) async {
    _run = Object();
    ref.onDispose(() => _run = null);
    while (true) {
      final limit = _limit;
      final thread = await _fetch(limit);
      // Older messages were asked for meanwhile; do not go back to the shorter part.
      if (limit >= _limit) return thread;
    }
  }

  Future<ChatThread> _fetch(int limit) async {
    // One more than shown tells whether there is anything older.
    final messages = await ref
        .read(chatRepositoryProvider)
        .getMessages(conversationId: arg, limit: limit + 1);
    return messages.length > limit
        ? (
            messages: messages.sublist(messages.length - limit),
            hasOlder: true,
          )
        : (messages: messages, hasOlder: false);
  }

  /// Loads the next older messages. Throws, leaving the thread as it was, when that fails.
  Future<void> loadOlder() async {
    final run = _run;
    final before = _limit;
    _limit = before + kChatPageSize;
    try {
      final thread = await _fetch(_limit);
      // If the thread refreshed meanwhile, that refresh already uses the new limit.
      if (run != null && identical(run, _run)) state = AsyncData(thread);
    } catch (_) {
      _limit = before;
      rethrow;
    }
  }
}
