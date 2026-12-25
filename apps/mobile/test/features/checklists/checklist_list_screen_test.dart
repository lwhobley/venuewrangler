import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:venuewrangler_mobile/core/auth/auth_providers.dart';
import 'package:venuewrangler_mobile/core/offline/offline_queue_providers.dart';
import 'package:venuewrangler_mobile/core/offline/offline_queue_store.dart';
import 'package:venuewrangler_mobile/core/offline/pending_mutation.dart';
import 'package:venuewrangler_mobile/features/checklists/application/checklists_providers.dart';
import 'package:venuewrangler_mobile/features/checklists/data/checklists_repository.dart';
import 'package:venuewrangler_mobile/features/checklists/domain/checklist_item_check.dart';
import 'package:venuewrangler_mobile/features/checklists/domain/checklist_template.dart';
import 'package:venuewrangler_mobile/features/checklists/domain/item_result.dart';
import 'package:venuewrangler_mobile/features/checklists/presentation/checklist_list_screen.dart';
import 'package:venuewrangler_mobile/features/venues/application/venues_providers.dart';
import 'package:venuewrangler_mobile/features/venues/domain/venue.dart';

class _InMemoryOfflineQueueStore implements OfflineQueueStore {
  List<PendingMutation> saved = const [];

  @override
  Future<List<PendingMutation>> loadAll() async => saved;

  @override
  Future<void> saveAll(List<PendingMutation> mutations) async {
    saved = mutations;
  }
}

class _FakeChecklistsRepository implements ChecklistsRepository {
  _FakeChecklistsRepository(this.templates);

  final List<ChecklistTemplate> templates;

  @override
  Future<List<ChecklistTemplate>> fetchTemplatesForVenue(
    String venueId,
  ) async =>
      templates;

  @override
  Future<List<ChecklistTemplateItem>> fetchItemsForTemplate(
    String templateId,
  ) async =>
      const [];

  @override
  Future<void> submitCompletion({
    required String completionId,
    required String templateId,
    required List<ItemResult> itemResults,
    String? businessDate,
    String? notes,
  }) async {}

  @override
  Future<String> fetchBusinessDate(String templateId) async => '2026-12-09';

  @override
  Stream<List<ChecklistItemCheck>> streamChecks(
    String templateId,
    String businessDate,
  ) =>
      Stream.value(const []);

  @override
  Future<void> setItemChecked({
    required String itemId,
    required String businessDate,
    required bool checked,
  }) async {}

  @override
  Future<Map<String, String>> fetchDisplayNames(Set<String> userIds) async =>
      const {};
}

void main() {
  final venue = Venue(
    id: 'venue-1',
    organizationId: 'org-1',
    name: 'Venue One',
    createdAt: DateTime(2026),
  );

  testWidgets('shows an empty state when the venue has no checklist templates',
      (tester) async {
    await tester.pumpWidget(
      ProviderScope(
        overrides: [
          activeVenueProvider.overrideWith((ref) => venue),
          checklistsRepositoryProvider
              .overrideWithValue(_FakeChecklistsRepository(const [])),
          offlineQueueStoreProvider
              .overrideWithValue(_InMemoryOfflineQueueStore()),
        ],
        child: const MaterialApp(home: ChecklistListScreen()),
      ),
    );
    await tester.pumpAndSettle();

    expect(find.textContaining('No checklists set up'), findsOneWidget);
  });

  testWidgets('lists checklist templates for the active venue', (tester) async {
    const template = ChecklistTemplate(
      id: 'template-1',
      venueId: 'venue-1',
      title: 'Opening checklist',
    );

    await tester.pumpWidget(
      ProviderScope(
        overrides: [
          activeVenueProvider.overrideWith((ref) => venue),
          checklistsRepositoryProvider
              .overrideWithValue(_FakeChecklistsRepository([template])),
          offlineQueueStoreProvider
              .overrideWithValue(_InMemoryOfflineQueueStore()),
        ],
        child: const MaterialApp(home: ChecklistListScreen()),
      ),
    );
    await tester.pumpAndSettle();

    expect(find.text('Opening checklist'), findsOneWidget);
  });

  testWidgets(
      'a sign-off that could not be synced is shown with the reason and can '
      'be dismissed', (tester) async {
    const template = ChecklistTemplate(
      id: 'template-1',
      venueId: 'venue-1',
      title: 'Opening checklist',
    );
    PendingMutation conflict(String id, String userId) =>
        buildChecklistCompletionMutation(
          completionId: id,
          templateId: 'template-1',
          itemResults: const [],
          userId: userId,
        ).withConflict('You no longer have permission to submit this.');
    final store = _InMemoryOfflineQueueStore()
      ..saved = [conflict('mine', 'user-1'), conflict('theirs', 'user-2')];

    await tester.pumpWidget(
      ProviderScope(
        overrides: [
          activeVenueProvider.overrideWith((ref) => venue),
          currentUserIdProvider.overrideWith((ref) => 'user-1'),
          checklistsRepositoryProvider
              .overrideWithValue(_FakeChecklistsRepository([template])),
          offlineQueueStoreProvider.overrideWithValue(store),
        ],
        child: const MaterialApp(home: ChecklistListScreen()),
      ),
    );
    await tester.pumpAndSettle();

    // Only this user's; the other account's stays queued for them.
    expect(find.byType(MaterialBanner), findsOneWidget);
    expect(
      find.text(
        'Your offline submission of "Opening checklist" was not saved. '
        'You no longer have permission to submit this.',
      ),
      findsOneWidget,
    );

    await tester.tap(find.text('Dismiss'));
    await tester.pumpAndSettle();

    expect(find.byType(MaterialBanner), findsNothing);
    expect(store.saved.map((m) => m.id), ['theirs']);
    expect(find.text('Opening checklist'), findsOneWidget);
  });
}
