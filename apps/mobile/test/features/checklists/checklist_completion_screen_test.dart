import 'dart:async';
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:go_router/go_router.dart';
import 'package:venuewrangler_mobile/core/auth/auth_providers.dart';
import 'package:venuewrangler_mobile/core/offline/offline_queue_providers.dart';
import 'package:venuewrangler_mobile/core/offline/offline_queue_store.dart';
import 'package:venuewrangler_mobile/core/offline/pending_mutation.dart';
import 'package:venuewrangler_mobile/features/checklists/application/checklists_providers.dart';
import 'package:venuewrangler_mobile/features/checklists/data/checklists_repository.dart';
import 'package:venuewrangler_mobile/features/checklists/domain/checklist_item_check.dart';
import 'package:venuewrangler_mobile/features/checklists/domain/checklist_template.dart';
import 'package:venuewrangler_mobile/features/checklists/domain/item_result.dart';
import 'package:venuewrangler_mobile/features/checklists/presentation/checklist_completion_screen.dart';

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
  _FakeChecklistsRepository(this.items);

  final List<ChecklistTemplateItem> items;
  List<ItemResult>? lastSubmittedResults;
  String date = '2026-12-09';
  String? submittedDay;
  Completer<void>? write;
  bool missEvent = false;
  bool simulateOffline = false;

  @override
  Future<List<ChecklistTemplate>> fetchTemplatesForVenue(
    String venueId,
  ) async =>
      const [];

  @override
  Future<List<ChecklistTemplateItem>> fetchItemsForTemplate(
    String templateId,
  ) async =>
      items;

  @override
  Future<void> submitCompletion({
    required String completionId,
    required String templateId,
    required List<ItemResult> itemResults,
    String? businessDate,
    String? notes,
  }) async {
    await submitGate?.future;
    if (simulateOffline) {
      throw const SocketException('network unreachable');
    }
    submittedDay = businessDate;
    lastSubmittedResults = itemResults;
  }

  /// When set, a submission waits for it, so a test can act while the request is in flight.
  Completer<void>? submitGate;

  /// Today's checks, as the server holds them; every change is pushed to [streamChecks].
  final checks = <ChecklistItemCheck>[];
  final _changes = StreamController<List<ChecklistItemCheck>>.broadcast();
  final setCalls = <(String, bool)>[];

  void _push() => _changes.add(List.of(checks));

  /// Simulates another device ticking an item.
  void checkFromAnotherDevice(String itemId, {required String by}) {
    checks.add(
      ChecklistItemCheck(
        id: 'check-$itemId',
        templateId: 'template-1',
        itemId: itemId,
        businessDate: '2026-12-09',
        checkedBy: by,
        checkedAt: DateTime(2026, 12, 9, 21, 30),
      ),
    );
    if (!missEvent) _push();
  }

  @override
  Future<String> fetchBusinessDate(String templateId) async => date;

  /// When set, the first read of today's checks waits for it.
  Completer<void>? checksGate;

  /// Thrown by the first read of today's checks while set.
  Object? checksError;

  /// Simulates the live connection dropping after the checks have loaded.
  void dropLiveConnection() =>
      _changes.addError(const SocketException('network unreachable'));

  @override
  Stream<List<ChecklistItemCheck>> streamChecks(
    String templateId,
    String businessDate,
  ) async* {
    await checksGate?.future;
    if (checksError != null) throw checksError!;
    yield List.of(checks);
    yield* _changes.stream;
  }

  @override
  Future<void> setItemChecked({
    required String itemId,
    required String businessDate,
    required bool checked,
  }) async {
    await write?.future;
    setCalls.add((itemId, checked));
    checks.removeWhere((c) => c.itemId == itemId);
    if (checked) {
      checks.add(
        ChecklistItemCheck(
          id: 'check-$itemId',
          templateId: 'template-1',
          itemId: itemId,
          businessDate: '2026-12-09',
          checkedBy: 'user-1',
          checkedAt: DateTime(2026, 12, 9, 21),
        ),
      );
    }
    if (!missEvent) _push();
  }

  @override
  Future<Map<String, String>> fetchDisplayNames(Set<String> userIds) async => {
        for (final id in userIds)
          if (id == 'user-2') id: 'Alex',
      };
}

void main() {
  final items = [
    const ChecklistTemplateItem(
      id: 'item-1',
      templateId: 'template-1',
      label: 'Unlock door',
      position: 1,
    ),
    const ChecklistTemplateItem(
      id: 'item-2',
      templateId: 'template-1',
      label: 'Turn on lights',
      position: 2,
    ),
  ];

  Widget buildHarness(
    _FakeChecklistsRepository fakeRepo, {
    _InMemoryOfflineQueueStore? store,
  }) {
    final router = GoRouter(
      initialLocation: '/list',
      routes: [
        GoRoute(
          path: '/list',
          builder: (context, state) =>
              const Scaffold(body: Text('Back on list')),
        ),
        GoRoute(
          path: '/detail',
          builder: (context, state) =>
              const ChecklistCompletionScreen(templateId: 'template-1'),
        ),
      ],
    );

    return ProviderScope(
      overrides: [
        checklistsRepositoryProvider.overrideWithValue(fakeRepo),
        currentUserIdProvider.overrideWithValue('user-1'),
        offlineQueueStoreProvider
            .overrideWithValue(store ?? _InMemoryOfflineQueueStore()),
      ],
      child: MaterialApp.router(routerConfig: router),
    );
  }

  testWidgets(
      'submitting online calls the repository with checked item results and pops back',
      (tester) async {
    final fakeRepo = _FakeChecklistsRepository(items);

    await tester.pumpWidget(buildHarness(fakeRepo));
    await tester.pumpAndSettle();
    // Navigate to the detail route the same way the list screen does.
    final router = GoRouter.of(tester.element(find.byType(Scaffold)));
    unawaited(router.push<void>('/detail'));
    await tester.pumpAndSettle();

    expect(find.text('Unlock door'), findsOneWidget);

    await tester.tap(find.text('Unlock door'));
    await tester.pumpAndSettle();

    await tester.tap(find.widgetWithText(FilledButton, 'Submit'));
    await tester.pumpAndSettle();

    expect(fakeRepo.lastSubmittedResults, isNotNull);
    expect(
      fakeRepo.lastSubmittedResults!
          .firstWhere((r) => r.itemId == 'item-1')
          .checked,
      isTrue,
    );
    expect(
      fakeRepo.lastSubmittedResults!
          .firstWhere((r) => r.itemId == 'item-2')
          .checked,
      isFalse,
    );
    expect(fakeRepo.setCalls, [('item-1', true)]);
    expect(find.text('Back on list'), findsOneWidget);
  });

  testWidgets(
      'a checkmark made on another device appears live with who made it',
      (tester) async {
    final fakeRepo = _FakeChecklistsRepository(items);

    await tester.pumpWidget(buildHarness(fakeRepo));
    await tester.pumpAndSettle();
    final router = GoRouter.of(tester.element(find.byType(Scaffold)));
    unawaited(router.push<void>('/detail'));
    await tester.pumpAndSettle();

    expect(find.text('0 of 2 done today'), findsOneWidget);

    fakeRepo.checkFromAnotherDevice('item-2', by: 'user-2');
    await tester.pumpAndSettle();

    final tile = tester.widget<CheckboxListTile>(
      find.widgetWithText(CheckboxListTile, 'Turn on lights'),
    );
    expect(tile.value, isTrue);
    expect(find.textContaining('Checked by Alex'), findsOneWidget);
    expect(find.text('1 of 2 done today'), findsOneWidget);
  });

  test('per-person checks only count for their owner', () {
    final checks = [
      ChecklistItemCheck(
        id: 'a',
        templateId: 't',
        itemId: 'shared',
        businessDate: '2026-12-09',
        checkedAt: DateTime(2026),
      ),
      ChecklistItemCheck(
        id: 'b',
        templateId: 't',
        itemId: 'mine',
        businessDate: '2026-12-09',
        ownerId: 'me',
        checkedAt: DateTime(2026),
      ),
      ChecklistItemCheck(
        id: 'c',
        templateId: 't',
        itemId: 'theirs',
        businessDate: '2026-12-09',
        ownerId: 'someone-else',
        checkedAt: DateTime(2026),
      ),
      ChecklistItemCheck(
        id: 'd',
        templateId: 'other-template',
        itemId: 'elsewhere',
        businessDate: '2026-12-09',
        checkedAt: DateTime(2026),
      ),
    ];

    expect(
      checksForUser(checks, templateId: 't', userId: 'me').keys.toSet(),
      {'shared', 'mine'},
    );
  });

  testWidgets('submitting while offline queues the mutation and pops back',
      (tester) async {
    final fakeRepo = _FakeChecklistsRepository(items)..simulateOffline = true;

    await tester.pumpWidget(buildHarness(fakeRepo));
    await tester.pumpAndSettle();
    final router = GoRouter.of(tester.element(find.byType(Scaffold)));
    unawaited(router.push<void>('/detail'));
    await tester.pumpAndSettle();

    await tester.tap(find.widgetWithText(FilledButton, 'Submit'));
    await tester.pumpAndSettle();

    expect(fakeRepo.lastSubmittedResults, isNull);
    expect(find.textContaining('Saved offline'), findsOneWidget);
    expect(find.text('Back on list'), findsOneWidget);
  });

  group('submitting waits for the live checks', () {
    Finder submit() => find.widgetWithText(FilledButton, 'Submit');
    bool submitEnabled(WidgetTester tester) =>
        tester.widget<FilledButton>(submit()).onPressed != null;

    Future<void> open(
      WidgetTester tester,
      _FakeChecklistsRepository repo,
    ) async {
      await tester.pumpWidget(buildHarness(repo));
      await tester.pumpAndSettle();
      final router = GoRouter.of(tester.element(find.byType(Scaffold)));
      unawaited(router.push<void>('/detail'));
      await tester.pumpAndSettle();
    }

    testWidgets('a reversal before the check echo wins at sign-off',
        (tester) async {
      final repo = _FakeChecklistsRepository(items)..missEvent = true;
      await open(tester, repo);
      repo.checksGate = Completer<void>();
      await tester.tap(find.text('Unlock door'));
      await tester.pumpAndSettle();
      expect(repo.checks.single.itemId, 'item-1');
      expect(submitEnabled(tester), isFalse);

      // The next snapshot contains only the other worker's change.
      repo.checks.clear();
      repo.checkFromAnotherDevice('item-2', by: 'user-2');
      repo.checksGate!.complete();
      await tester.pumpAndSettle();
      expect(find.text('1 of 2 done today'), findsOneWidget);
      await tester.tap(submit());
      await tester.pumpAndSettle();
      expect(
        {for (final r in repo.lastSubmittedResults!) r.itemId: r.checked},
        {'item-1': false, 'item-2': true},
      );
    });

    testWidgets('a failed refresh preserves an acknowledged check',
        (tester) async {
      final repo = _FakeChecklistsRepository(items)..missEvent = true;
      await open(tester, repo);
      repo.checksError = const SocketException('offline');
      await tester.tap(find.text('Unlock door'));
      await tester.pumpAndSettle();
      expect(find.text('1 of 2 done today'), findsOneWidget);
      expect(submitEnabled(tester), isTrue);
      await tester.tap(submit());
      await tester.pumpAndSettle();
      expect(repo.lastSubmittedResults!.first.checked, isTrue);
    });

    testWidgets('a rejected check cannot enter a sign-off', (tester) async {
      final repo = _FakeChecklistsRepository(items)..write = Completer<void>();
      await open(tester, repo);
      await tester.tap(find.text('Unlock door'));
      await tester.pumpAndSettle();
      expect(submitEnabled(tester), isFalse);
      repo.write!.completeError(Exception('refused'));
      await tester.pumpAndSettle();
      expect(submitEnabled(tester), isTrue);
      await tester.tap(submit());
      await tester.pumpAndSettle();
      expect(repo.lastSubmittedResults!.first.checked, isFalse);
    });

    for (final delayed in [false, true]) {
      testWidgets('new day drops a pending check (delayed reply: $delayed)',
          (tester) async {
        final repo = _FakeChecklistsRepository(items)..missEvent = true;
        if (delayed) repo.write = Completer<void>();
        await open(tester, repo);
        await tester.tap(find.text('Unlock door'));
        await tester.pumpAndSettle();
        repo.date = '2026-12-10';
        repo.checks.clear();
        await tester.pump(const Duration(minutes: 1));
        await tester.pumpAndSettle();
        repo.write?.complete();
        await tester.pumpAndSettle();
        await tester.tap(submit());
        await tester.pumpAndSettle();
        expect(repo.submittedDay, '2026-12-10');
        expect(repo.lastSubmittedResults!.first.checked, isFalse);
      });
    }

    testWidgets('disabled while they load, then records them as ticked',
        (tester) async {
      final repo = _FakeChecklistsRepository(items)
        ..checkFromAnotherDevice('item-1', by: 'user-2')
        ..checksGate = Completer<void>();
      await open(tester, repo);

      expect(find.text('Unlock door'), findsOneWidget);
      expect(submitEnabled(tester), isFalse);
      expect(
        find.textContaining("Loading today's checkmarks"),
        findsOneWidget,
      );

      repo.checksGate!.complete();
      await tester.pumpAndSettle();
      expect(submitEnabled(tester), isTrue);
      await tester.tap(submit());
      await tester.pumpAndSettle();
      expect(
        {for (final r in repo.lastSubmittedResults!) r.itemId: r.checked},
        {'item-1': true, 'item-2': false},
      );
    });

    testWidgets('a failed load says so and can be retried', (tester) async {
      final repo = _FakeChecklistsRepository(items)
        ..checksError = const SocketException('network unreachable');
      await open(tester, repo);

      expect(submitEnabled(tester), isFalse);
      expect(
        find.textContaining("Couldn't load today's checkmarks"),
        findsOneWidget,
      );

      repo.checksError = null;
      await tester.tap(find.text('Retry'));
      await tester.pumpAndSettle();
      expect(submitEnabled(tester), isTrue);
      expect(find.textContaining("Couldn't load"), findsNothing);
    });

    testWidgets('losing the connection after they loaded still submits',
        (tester) async {
      final repo = _FakeChecklistsRepository(items)..simulateOffline = true;
      await open(tester, repo);
      repo.dropLiveConnection();
      await tester.pumpAndSettle();

      expect(
        find.text('Live updates are unavailable right now.'),
        findsOneWidget,
      );
      await tester.tap(submit());
      await tester.pumpAndSettle();
      expect(find.textContaining('Saved offline'), findsOneWidget);
    });
  });

  testWidgets(
      'closing the screen while a submission is in flight still queues it '
      'when the network fails', (tester) async {
    final store = _InMemoryOfflineQueueStore();
    final fakeRepo = _FakeChecklistsRepository(items)
      ..simulateOffline = true
      ..submitGate = Completer<void>();

    await tester.pumpWidget(buildHarness(fakeRepo, store: store));
    await tester.pumpAndSettle();
    final router = GoRouter.of(tester.element(find.byType(Scaffold)));
    unawaited(router.push<void>('/detail'));
    await tester.pumpAndSettle();

    await tester.tap(find.widgetWithText(FilledButton, 'Submit'));
    await tester.pump();
    router.pop();
    await tester.pumpAndSettle();
    expect(find.text('Back on list'), findsOneWidget);

    fakeRepo.submitGate!.complete();
    await tester.pumpAndSettle();

    expect(tester.takeException(), isNull);
    expect(store.saved.single.payload['businessDate'], '2026-12-09');
    expect(
      store.saved.map((m) => m.kind),
      [kChecklistCompletionSubmitMutationKind],
    );
  });
}
