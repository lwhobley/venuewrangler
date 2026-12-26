import 'package:supabase_flutter/supabase_flutter.dart';

import '../../../core/errors/unapplied_update.dart';
import '../../../core/network/paged_rows.dart';
import '../../../core/network/retry_created_row.dart';
import '../domain/operational_task.dart';

/// As with the other Phase 2 repositories, authorization is enforced entirely by Postgres
/// RLS and the `enforce_task_update_scope`/`prepare_task_insert` triggers (see
/// supabase/migrations/20261002010000_tasks_schema.sql) — this class does not re-check role
/// or ownership itself, because a modified client could not bypass the database layer
/// anyway. A denied write surfaces as a `PostgrestException`; callers should catch it and
/// show the user why (see TaskListScreen).
abstract interface class TasksRepository {
  Future<List<OperationalTask>> fetchTasksForVenue(String venueId);

  Future<void> createTask({
    String? requestId,
    required String venueId,
    required String title,
    String? description,
    DateTime? dueAt,
    String? assignedTo,
  });

  Future<void> updateStatus(String taskId, TaskStatus status);

  /// Gives the task to a member of the venue, or to nobody. Managers only.
  Future<void> assignTask(String taskId, String? userId);

  /// Like [updateStatus], but only applies when the row's `updated_at` still equals
  /// [expectedUpdatedAt] — an optimistic-concurrency check. Returns `false` (no exception)
  /// when the row changed in the meantime or no longer exists, so the caller can treat that
  /// as a conflict rather than assume the write succeeded. Used by the offline queue handler
  /// (see features/tasks/application/tasks_providers.dart) for mutations that were queued
  /// while offline and may now be stale.
  Future<bool> updateStatusIfUnchanged(
    String taskId,
    TaskStatus status,
    DateTime expectedUpdatedAt,
  );

  Future<void> deleteTask(String taskId);
}

class SupabaseTasksRepository implements TasksRepository {
  const SupabaseTasksRepository(this._client);

  final SupabaseClient _client;

  @override
  Future<List<OperationalTask>> fetchTasksForVenue(String venueId) async {
    final rows = await fetchAllRows(
      (from, to) => _client
          .from('operational_tasks')
          .select()
          .eq('venue_id', venueId)
          .order('created_at', ascending: false)
          .order('id')
          .range(from, to),
    );

    // Skip unknown-status rows instead of failing the entire list.
    return rows
        .map(OperationalTask.tryFromJson)
        .whereType<OperationalTask>()
        .toList(growable: false);
  }

  @override
  Future<void> createTask({
    String? requestId,
    required String venueId,
    required String title,
    String? description,
    DateTime? dueAt,
    String? assignedTo,
  }) async {
    await createVenueRow(
      _client,
      'operational_tasks',
      {
        'venue_id': venueId,
        'title': title,
        if (description != null && description.isNotEmpty)
          'description': description,
        if (dueAt != null) 'due_at': dueAt.toUtc().toIso8601String(),
        if (assignedTo != null) 'assigned_to': assignedTo,
      },
      requestId: requestId,
    );
  }

  @override
  Future<void> assignTask(String taskId, String? userId) async {
    final rows = await _client
        .from('operational_tasks')
        .update({'assigned_to': userId})
        .eq('id', taskId)
        .select('id');
    if (rows.isEmpty) {
      await throwForUnappliedUpdate(
        rowExists: () => rowExistsById(_client, 'operational_tasks', taskId),
        denialMessage: 'Task assignment was not applied',
      );
    }
  }

  @override
  Future<void> updateStatus(String taskId, TaskStatus status) async {
    final rows = await _client
        .from('operational_tasks')
        .update({'status': status.toDb()})
        .eq('id', taskId)
        .select('id');
    if (rows.isEmpty) {
      throw const PostgrestException(
        message: 'Task update was not applied',
        code: '42501',
      );
    }
  }

  @override
  Future<bool> updateStatusIfUnchanged(
    String taskId,
    TaskStatus status,
    DateTime expectedUpdatedAt,
  ) async {
    final rows = await _client
        .from('operational_tasks')
        .update({'status': status.toDb()})
        .eq('id', taskId)
        .eq('updated_at', expectedUpdatedAt.toIso8601String())
        .select();

    if (rows.isNotEmpty) return true;
    final current = await _client
        .from('operational_tasks')
        .select('updated_at,status')
        .eq('id', taskId)
        .maybeSingle();
    if (current?['status'] == status.toDb()) return true;
    if (current != null &&
        DateTime.parse(current['updated_at'] as String)
            .isAtSameMomentAs(expectedUpdatedAt)) {
      throw const PostgrestException(
        message: 'Task update was not applied',
        code: '42501',
      );
    }
    return false;
  }

  @override
  Future<void> deleteTask(String taskId) async {
    final rows = await _client
        .from('operational_tasks')
        .delete()
        .eq('id', taskId)
        .select('id');
    if (rows.isEmpty) {
      throw const PostgrestException(
        message: 'Task deletion was not applied',
        code: '42501',
      );
    }
  }
}
