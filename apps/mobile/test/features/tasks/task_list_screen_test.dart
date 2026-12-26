import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:venuewrangler_mobile/core/auth/auth_providers.dart';
import 'package:venuewrangler_mobile/core/offline/offline_queue_providers.dart';
import 'package:venuewrangler_mobile/core/offline/offline_queue_store.dart';
import 'package:venuewrangler_mobile/core/offline/pending_mutation.dart';
import 'package:venuewrangler_mobile/features/tasks/application/tasks_providers.dart';
import 'package:venuewrangler_mobile/features/tasks/data/tasks_repository.dart';
import 'package:venuewrangler_mobile/features/tasks/domain/operational_task.dart';
import 'package:venuewrangler_mobile/features/tasks/presentation/task_list_screen.dart';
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

class _FakeTasksRepository implements TasksRepository {
  _FakeTasksRepository(this.tasks);

  List<OperationalTask> tasks;
  String? lastStatusUpdateTaskId;
  TaskStatus? lastStatusUpdateValue;
  String? lastCreatedTitle;

  /// When true, [updateStatus] throws, simulating no connectivity, so the screen falls back
  /// to queuing the change via the offline queue.
  bool simulateOffline = false;

  @override
  Future<void> assignTask(String taskId, String? userId) async {}

  @override
  Future<List<OperationalTask>> fetchTasksForVenue(String venueId) async =>
      tasks;

  @override
  Future<void> createTask({
    String? requestId,
    required String venueId,
    required String title,
    String? description,
    DateTime? dueAt,
    String? assignedTo,
  }) async {
    createRequestIds.add(requestId);
    if (createError != null) throw createError!;
    lastCreatedTitle = title;
  }

  final createRequestIds = <String?>[];

  /// Thrown by [createTask] when set, after the attempt is recorded.
  Object? createError;

  @override
  Future<void> updateStatus(String taskId, TaskStatus status) async {
    if (simulateOffline) {
      throw const SocketException('network unreachable');
    }
    lastStatusUpdateTaskId = taskId;
    lastStatusUpdateValue = status;
  }

  /// The row's `updated_at` as the server holds it; every applied write moves it on, as the
  /// `sync_task_timestamps` trigger does.
  DateTime serverUpdatedAt = DateTime(2026);

  @override
  Future<bool> updateStatusIfUnchanged(
    String taskId,
    TaskStatus status,
    DateTime expectedUpdatedAt,
  ) async {
    if (expectedUpdatedAt != serverUpdatedAt) return false;
    serverUpdatedAt = serverUpdatedAt.add(const Duration(seconds: 1));
    lastStatusUpdateTaskId = taskId;
    lastStatusUpdateValue = status;
    return true;
  }

  @override
  Future<void> deleteTask(String taskId) async {}
}

void main() {
  final venue = Venue(
    id: 'venue-1',
    organizationId: 'org-1',
    name: 'Venue One',
    createdAt: DateTime(2026),
  );

  final openTask = OperationalTask(
    id: 'task-1',
    venueId: 'venue-1',
    organizationId: 'org-1',
    title: 'Restock ice',
    status: TaskStatus.open,
    createdAt: DateTime(2026),
    updatedAt: DateTime(2026),
  );

  List<Override> baseOverrides(_FakeTasksRepository fakeRepo) => [
        activeVenueProvider.overrideWith((ref) => venue),
        tasksRepositoryProvider.overrideWithValue(fakeRepo),
        offlineQueueStoreProvider
            .overrideWithValue(_InMemoryOfflineQueueStore()),
      ];

  testWidgets('shows an empty state when there are no tasks', (tester) async {
    await tester.pumpWidget(
      ProviderScope(
        overrides: baseOverrides(_FakeTasksRepository(const [])),
        child: const MaterialApp(home: TaskListScreen()),
      ),
    );
    await tester.pumpAndSettle();

    expect(find.text('No tasks yet.'), findsOneWidget);
  });

  testWidgets('lists tasks and toggling the checkbox updates status online',
      (tester) async {
    final fakeRepo = _FakeTasksRepository([openTask]);

    await tester.pumpWidget(
      ProviderScope(
        overrides: baseOverrides(fakeRepo),
        child: const MaterialApp(home: TaskListScreen()),
      ),
    );
    await tester.pumpAndSettle();

    expect(find.text('Restock ice'), findsOneWidget);

    await tester.tap(find.byType(CheckboxListTile));
    await tester.pumpAndSettle();

    expect(fakeRepo.lastStatusUpdateTaskId, 'task-1');
    expect(fakeRepo.lastStatusUpdateValue, TaskStatus.completed);
  });

  testWidgets(
      'toggling while offline queues the change and shows a syncing badge',
      (tester) async {
    final fakeRepo = _FakeTasksRepository([openTask])..simulateOffline = true;

    await tester.pumpWidget(
      ProviderScope(
        overrides: baseOverrides(fakeRepo),
        child: const MaterialApp(home: TaskListScreen()),
      ),
    );
    await tester.pumpAndSettle();

    await tester.tap(find.byType(CheckboxListTile));
    await tester.pumpAndSettle();

    expect(find.textContaining('Saved offline'), findsOneWidget);
    expect(find.text('Syncing…'), findsOneWidget);
    // The checkbox reflects the queued change optimistically even though the repository
    // call itself failed.
    final checkbox =
        tester.widget<CheckboxListTile>(find.byType(CheckboxListTile));
    expect(checkbox.value, isTrue);
  });

  testWidgets(
      'two offline changes to one task sync as one, not as a conflict with '
      'each other', (tester) async {
    final fakeRepo = _FakeTasksRepository([openTask])..simulateOffline = true;
    final store = _InMemoryOfflineQueueStore();

    await tester.pumpWidget(
      ProviderScope(
        overrides: [
          activeVenueProvider.overrideWith((ref) => venue),
          tasksRepositoryProvider.overrideWithValue(fakeRepo),
          offlineQueueStoreProvider.overrideWithValue(store),
          currentUserIdProvider.overrideWith((ref) => 'user-a'),
          offlineQueueHandlersProvider
              .overrideWith((ref) => ref.watch(taskMutationHandlersProvider)),
        ],
        child: const MaterialApp(home: TaskListScreen()),
      ),
    );
    await tester.pumpAndSettle();

    await tester.tap(find.byType(CheckboxListTile));
    await tester.pumpAndSettle();
    await tester.tap(find.byType(CheckboxListTile));
    await tester.pumpAndSettle();

    // One queued change: the latest status, against the timestamp the first was made with.
    expect(store.saved, hasLength(1));
    expect(store.saved.single.payload['status'], 'open');
    expect(
      store.saved.single.payload['expectedUpdatedAt'],
      openTask.updatedAt.toIso8601String(),
    );

    fakeRepo.simulateOffline = false;
    await ProviderScope.containerOf(tester.element(find.byType(TaskListScreen)))
        .read(offlineQueueControllerProvider.notifier)
        .flush();
    await tester.pumpAndSettle();

    expect(fakeRepo.lastStatusUpdateValue, TaskStatus.open);
    expect(find.byType(MaterialBanner), findsNothing);
    expect(store.saved, isEmpty);
  });

  testWidgets('creating a task from the dialog calls the repository',
      (tester) async {
    final fakeRepo = _FakeTasksRepository([]);

    await tester.pumpWidget(
      ProviderScope(
        overrides: baseOverrides(fakeRepo),
        child: const MaterialApp(home: TaskListScreen()),
      ),
    );
    await tester.pumpAndSettle();

    await tester.tap(find.byType(FloatingActionButton));
    await tester.pumpAndSettle();

    await tester.enterText(find.byType(TextField), 'New task title');
    await tester.tap(find.widgetWithText(FilledButton, 'Create'));
    await tester.pumpAndSettle();

    expect(fakeRepo.lastCreatedTitle, 'New task title');
  });

  testWidgets('retrying a failed task reuses its request ID', (tester) async {
    final fakeRepo = _FakeTasksRepository([])
      ..createError = const SocketException('network unreachable');

    await tester.pumpWidget(
      ProviderScope(
        overrides: baseOverrides(fakeRepo),
        child: const MaterialApp(home: TaskListScreen()),
      ),
    );
    await tester.pumpAndSettle();

    await tester.tap(find.byType(FloatingActionButton));
    await tester.pumpAndSettle();
    await tester.enterText(find.byType(TextField), 'New task title');
    await tester.tap(find.widgetWithText(FilledButton, 'Create'));
    await tester.pumpAndSettle();
    // The dialog stays open with what was typed, so the retry is the same request.
    expect(find.text('New task'), findsOneWidget);
    fakeRepo.createError = null;
    await tester.tap(find.widgetWithText(FilledButton, 'Create'));
    await tester.pumpAndSettle();

    expect(find.text('New task'), findsNothing);
    expect(fakeRepo.lastCreatedTitle, 'New task title');
    expect(fakeRepo.createRequestIds, hasLength(2));
    expect(fakeRepo.createRequestIds.first, isNotNull);
    expect(fakeRepo.createRequestIds.last, fakeRepo.createRequestIds.first);
  });

  group('offline queue is scoped to the signed-in user', () {
    PendingMutation queued(String id, String userId, {bool conflict = false}) {
      final mutation = PendingMutation(
        id: id,
        kind: kTaskStatusUpdateMutationKind,
        payload: {
          'taskId': 'task-1',
          'status': 'completed',
          'expectedUpdatedAt': DateTime(2026).toIso8601String(),
        },
        createdAt: DateTime(2026),
        userId: userId,
      );
      return conflict ? mutation.withConflict('changed first') : mutation;
    }

    Future<_InMemoryOfflineQueueStore> pumpAs(
      WidgetTester tester,
      String userId,
    ) async {
      final store = _InMemoryOfflineQueueStore()
        ..saved = [
          queued('a-conflict', 'user-a', conflict: true),
          queued('a-pending', 'user-a'),
        ];
      await tester.pumpWidget(
        ProviderScope(
          overrides: [
            activeVenueProvider.overrideWith((ref) => venue),
            tasksRepositoryProvider
                .overrideWithValue(_FakeTasksRepository([openTask])),
            offlineQueueStoreProvider.overrideWithValue(store),
            currentUserIdProvider.overrideWith((ref) => userId),
          ],
          child: const MaterialApp(home: TaskListScreen()),
        ),
      );
      await tester.pumpAndSettle();
      return store;
    }

    testWidgets("another user's conflict and pending status are hidden",
        (tester) async {
      await pumpAs(tester, 'user-b');

      expect(find.byType(MaterialBanner), findsNothing);
      expect(find.text('Syncing…'), findsNothing);
    });

    testWidgets('the owner sees and can dismiss their own conflict',
        (tester) async {
      final store = await pumpAs(tester, 'user-a');

      expect(find.byType(MaterialBanner), findsOneWidget);
      // The banner gives the reason stored with the conflict, whatever it was.
      expect(find.textContaining('changed first'), findsOneWidget);
      expect(find.text('Syncing…'), findsOneWidget);

      await tester.tap(find.text('Dismiss'));
      await tester.pumpAndSettle();

      expect(find.byType(MaterialBanner), findsNothing);
      expect(store.saved.map((m) => m.id), ['a-pending']);
    });
  });
}
