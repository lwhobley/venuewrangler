import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:venuewrangler_mobile/core/offline/pending_mutation.dart';
import 'package:venuewrangler_mobile/features/tasks/application/tasks_providers.dart';
import 'package:venuewrangler_mobile/features/tasks/data/tasks_repository.dart';
import 'package:venuewrangler_mobile/features/tasks/domain/operational_task.dart';

class _Repo implements TasksRepository {
  bool applies = true;
  int fetches = 0;

  @override
  Future<List<OperationalTask>> fetchTasksForVenue(String venueId) async {
    fetches++;
    return const [];
  }

  @override
  Future<bool> updateStatusIfUnchanged(
    String taskId,
    TaskStatus status,
    DateTime expectedUpdatedAt,
  ) async =>
      applies;

  @override
  dynamic noSuchMethod(Invocation invocation) => throw UnimplementedError();
}

OperationalTask _task(String id) => OperationalTask(
      id: id,
      venueId: 'venue-1',
      organizationId: 'org-1',
      title: 'Restock ice',
      status: TaskStatus.open,
      createdAt: DateTime(2026),
      updatedAt: DateTime(2026),
    );

void main() {
  group('queued status change handler', () {
    late _Repo repo;
    late ProviderContainer container;

    Future<MutationResult> apply() => container
            .read(taskMutationHandlersProvider)[kTaskStatusUpdateMutationKind]!(
          buildTaskStatusUpdateMutation(
            task: _task('task-1'),
            newStatus: TaskStatus.completed,
          ).payload,
        );

    setUp(() async {
      repo = _Repo();
      container = ProviderContainer(
        overrides: [tasksRepositoryProvider.overrideWithValue(repo)],
      );
      addTearDown(container.dispose);
      // A screen is showing the list.
      container.listen(tasksForVenueProvider('venue-1'), (_, __) {});
      await container.read(tasksForVenueProvider('venue-1').future);
    });

    test('an applied change refetches the task list', () async {
      final result = await apply();
      await container.read(tasksForVenueProvider('venue-1').future);

      expect(result.outcome, MutationOutcome.applied);
      expect(repo.fetches, 2);
    });

    test('a conflict leaves the list alone', () async {
      repo.applies = false;

      final result = await apply();
      await container.read(tasksForVenueProvider('venue-1').future);

      expect(result.outcome, MutationOutcome.conflict);
      expect(repo.fetches, 1);
    });
  });

  group('supersedeTaskStatusUpdate', () {
    PendingMutation change(String taskId, TaskStatus status, DateTime at) =>
        buildTaskStatusUpdateMutation(
          task: OperationalTask(
            id: taskId,
            venueId: 'venue-1',
            organizationId: 'org-1',
            title: 'Restock ice',
            status: TaskStatus.open,
            createdAt: DateTime(2026),
            updatedAt: at,
          ),
          newStatus: status,
          userId: 'user-a',
        );

    test('a newer change to the same task keeps the first expectedUpdatedAt',
        () {
      final queued = change('task-1', TaskStatus.completed, DateTime(2026));
      final next = change('task-1', TaskStatus.open, DateTime(2026, 2));

      final merged = supersedeTaskStatusUpdate(queued, next)!;

      expect(merged.id, next.id);
      expect(merged.userId, 'user-a');
      expect(merged.payload, {
        'taskId': 'task-1',
        'status': 'open',
        'expectedUpdatedAt': DateTime(2026).toIso8601String(),
      });
    });

    test('other tasks and other kinds of change are left queued', () {
      final next = change('task-1', TaskStatus.open, DateTime(2026));

      expect(
        supersedeTaskStatusUpdate(
          change('task-2', TaskStatus.completed, DateTime(2026)),
          next,
        ),
        isNull,
      );
      expect(
        supersedeTaskStatusUpdate(
          PendingMutation(
            id: 'other',
            kind: 'incident_report',
            payload: const {'taskId': 'task-1'},
            createdAt: DateTime(2026),
          ),
          next,
        ),
        isNull,
      );
    });
  });
}
