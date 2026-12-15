import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:supabase_flutter/supabase_flutter.dart';

import '../../../core/network/supabase_providers.dart';
import '../../../core/offline/pending_mutation.dart';
import '../data/tasks_repository.dart';
import '../domain/operational_task.dart';

final tasksRepositoryProvider = Provider<TasksRepository>((ref) {
  final client = ref.watch(supabaseClientProvider);
  return SupabaseTasksRepository(client);
});

final tasksForVenueProvider = FutureProvider.autoDispose
    .family<List<OperationalTask>, String>((ref, venueId) {
  return ref.watch(tasksRepositoryProvider).fetchTasksForVenue(venueId);
});

/// Mutation kind used for a task status change made while offline. Payload: `taskId`,
/// `status` (TaskStatus.toDb() string), `expectedUpdatedAt` (ISO 8601 — the task's
/// `updated_at` at the moment the change was made locally; see
/// TasksRepository.updateStatusIfUnchanged for why).
const String kTaskStatusUpdateMutationKind = 'task_status_update';

PendingMutation buildTaskStatusUpdateMutation({
  required OperationalTask task,
  required TaskStatus newStatus,
  String? userId,
}) {
  return PendingMutation(
    id: '${task.id}-${DateTime.now().microsecondsSinceEpoch}',
    kind: kTaskStatusUpdateMutationKind,
    createdAt: DateTime.now(),
    userId: userId,
    payload: {
      'taskId': task.id,
      'status': newStatus.toDb(),
      'expectedUpdatedAt': task.updatedAt.toIso8601String(),
    },
  );
}

/// For `OfflineQueueController.enqueue(supersede:)`. Two queued changes to one task would
/// carry the same `expectedUpdatedAt`: the first to sync moves the task's `updated_at`, and
/// the second would then be rejected as changed by someone else. So a newer change replaces
/// the queued one, keeping the timestamp the queued one was made against.
PendingMutation? supersedeTaskStatusUpdate(
  PendingMutation queued,
  PendingMutation next,
) {
  if (queued.kind != kTaskStatusUpdateMutationKind ||
      queued.payload['taskId'] != next.payload['taskId']) {
    return null;
  }
  return PendingMutation(
    id: next.id,
    kind: next.kind,
    createdAt: next.createdAt,
    userId: next.userId,
    payload: {
      ...next.payload,
      'expectedUpdatedAt': queued.payload['expectedUpdatedAt'],
    },
  );
}

/// Registered into the app-wide offline-queue handler map by app/bootstrap.dart (see
/// core/offline/offline_queue_providers.dart's offlineQueueHandlersProvider) so core/offline
/// never has to import this feature directly.
final taskMutationHandlersProvider =
    Provider<Map<String, MutationHandler>>((ref) {
  final repo = ref.watch(tasksRepositoryProvider);

  Future<MutationResult> handleStatusUpdate(
    Map<String, dynamic> payload,
  ) async {
    final taskId = payload['taskId'] as String;
    final status = TaskStatus.fromDb(payload['status'] as String);
    final expectedUpdatedAt =
        DateTime.parse(payload['expectedUpdatedAt'] as String);

    try {
      final applied =
          await repo.updateStatusIfUnchanged(taskId, status, expectedUpdatedAt);
      // The queued change no longer overrides the list, so the list must show the saved one.
      if (applied) ref.invalidate(tasksForVenueProvider);
      return applied
          ? const MutationResult(MutationOutcome.applied)
          : const MutationResult(
              MutationOutcome.conflict,
              message:
                  'This task was changed by someone else before your update synced.',
            );
    } on PostgrestException catch (error) {
      if (error.code == '42501') {
        return const MutationResult(
          MutationOutcome.conflict,
          message: 'You no longer have permission to update this task.',
        );
      }
      rethrow; // network/5xx-shaped failures are retried by the queue controller.
    }
  }

  return {kTaskStatusUpdateMutationKind: handleStatusUpdate};
});
