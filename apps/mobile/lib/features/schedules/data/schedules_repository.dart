import 'dart:async';
import 'package:supabase_flutter/supabase_flutter.dart';

import '../../../core/network/paged_rows.dart';
import '../../../core/network/retry_created_row.dart';
import '../../../core/errors/unapplied_update.dart';

import '../domain/shift.dart';

/// The swap is no longer waiting on the claim the person was looking at: it was withdrawn, taken by
/// someone else or already decided.
class SwapChanged implements Exception {
  const SwapChanged();
}

/// As with the other Phase 2/3 repositories, RLS is the actual authority (see
/// supabase/migrations/20261002120000_schedules_schema.sql) — this class does not duplicate
/// role checks.
abstract interface class SchedulesRepository {
  Future<List<Shift>> fetchShiftsForVenue(String venueId);

  Future<void> createShift({
    String? requestId,
    required String venueId,
    String? staffId,
    String? roleLabel,
    String? section,
    required DateTime startTime,
    required DateTime endTime,
  });

  /// Moves/reassigns/edits a shift. [staffId] null with [clearStaff] makes it an open shift.
  Future<void> updateShift({
    required String shiftId,
    String? staffId,
    bool clearStaff = false,
    String? roleLabel,
    String? section,
    DateTime? startTime,
    DateTime? endTime,
    ShiftStatus? status,
  });

  /// Deletes a local draft or retains an exported shift as cancelled for POS publication.
  Future<void> deleteShift(String shiftId);

  Future<List<ShiftSwap>> fetchSwapsForVenue(String venueId);

  /// The job roles each person holds at the venue (user id → roles), from their HR profiles.
  /// Readable by any venue member; people with no roles set are left out.
  Future<Map<String, List<String>>> fetchJobRoles(String venueId);

  /// Caller must currently be assigned to [shiftId] — enforced by RLS
  /// (shift_swaps_insert_own_shift), not duplicated here.
  Future<void> requestSwap({required String shiftId, String? offeredTo});

  /// Offers to take the shift (status claimed). The shift stays with its current owner until
  /// a manager approves with [approveSwap]; the venue's managers are notified.
  Future<void> acceptSwap({
    required String swapId,
    required String accepterUserId,
  });

  /// Manager approval: the shift moves to whoever claimed it, via a database trigger.
  /// Applies only while [claimedBy] is still the one taking it, else throws [SwapChanged].
  Future<void> approveSwap(String swapId, {required String claimedBy});

  /// Puts a claimed swap back to open: a manager rejecting the claim, or the person who
  /// claimed it withdrawing. Anyone can then offer to take it again.
  /// Same condition as [approveSwap]; [claimedBy] is null when that person's account is gone.
  Future<void> reopenSwap(String swapId, {required String? claimedBy});

  Future<void> cancelSwap(String swapId);

  Future<void> declineSwap(String swapId);
}

class SupabaseSchedulesRepository implements SchedulesRepository {
  const SupabaseSchedulesRepository(this._client);

  final SupabaseClient _client;

  Stream<void> watchShifts(String venueId) => _watch('shifts', venueId);

  /// Its own channel: joining fails for the whole channel when a table is not published for
  /// realtime, and that must not stop shift updates.
  Stream<void> watchSwaps(String venueId) => _watch('shift_swaps', venueId);

  Stream<void> _watch(String table, String venueId) {
    late RealtimeChannel channel;
    late StreamController<void> changes;
    void notify() {
      if (!changes.isClosed) changes.add(null);
    }

    changes = StreamController<void>(
      onListen: () {
        final venueFilter = PostgresChangeFilter(
          type: PostgresChangeFilterType.eq,
          column: 'venue_id',
          value: venueId,
        );
        channel = _client
            .channel(
              '$table:$venueId:${DateTime.now().microsecondsSinceEpoch}',
            )
            .onPostgresChanges(
              event: PostgresChangeEvent.insert,
              schema: 'public',
              table: table,
              filter: venueFilter,
              callback: (_) => notify(),
            )
            .onPostgresChanges(
              event: PostgresChangeEvent.update,
              schema: 'public',
              table: table,
              filter: venueFilter,
              callback: (_) => notify(),
            )
            // Realtime cannot filter DELETE events, so any delete refreshes.
            .onPostgresChanges(
              event: PostgresChangeEvent.delete,
              schema: 'public',
              table: table,
              callback: (_) => notify(),
            )
            // The first REST read can finish before the channel joins. Refresh
            // on every join to cover edits made while we were disconnected.
            .subscribe((status, _) {
          if (status == RealtimeSubscribeStatus.subscribed) notify();
        });
      },
      onCancel: () async {
        await _client.removeChannel(channel);
        if (!changes.isClosed) await changes.close();
      },
    );
    return changes.stream;
  }

  @override
  Future<List<Shift>> fetchShiftsForVenue(String venueId) async {
    // The board allows dates one year either side of today. Bound that window
    // in SQL and page it, so years of old shifts cannot consume the first
    // 1,000 PostgREST rows and hide today's schedule.
    final now = DateTime.now().toUtc();
    final from = now.subtract(const Duration(days: 367)).toIso8601String();
    final to = now.add(const Duration(days: 367)).toIso8601String();
    const pageSize = 500;
    final shifts = <Shift>[];
    for (var offset = 0;; offset += pageSize) {
      final rows = await _client
          .from('shifts')
          .select()
          .eq('venue_id', venueId)
          .gte('start_time', from)
          .lte('start_time', to)
          .order('start_time', ascending: true)
          .order('id')
          .range(offset, offset + pageSize - 1);
      // Skip unknown-status rows instead of failing the entire schedule.
      shifts.addAll(rows.map(Shift.tryFromJson).whereType<Shift>());
      if (rows.length < pageSize) break;
    }
    return shifts;
  }

  @override
  Future<void> createShift({
    String? requestId,
    required String venueId,
    String? staffId,
    String? roleLabel,
    String? section,
    required DateTime startTime,
    required DateTime endTime,
  }) async {
    await createVenueRow(
      _client,
      'shifts',
      {
        'venue_id': venueId,
        if (staffId != null) 'staff_id': staffId,
        if (roleLabel != null) 'role_label': roleLabel,
        if (section != null && section.isNotEmpty) 'section': section,
        'start_time': startTime.toUtc().toIso8601String(),
        'end_time': endTime.toUtc().toIso8601String(),
      },
      requestId: requestId,
    );
  }

  @override
  Future<void> updateShift({
    required String shiftId,
    String? staffId,
    bool clearStaff = false,
    String? roleLabel,
    String? section,
    DateTime? startTime,
    DateTime? endTime,
    ShiftStatus? status,
  }) async {
    final patch = <String, dynamic>{
      if (clearStaff)
        'staff_id': null
      else if (staffId != null)
        'staff_id': staffId,
      // Empty string clears the role or the section.
      if (roleLabel != null) 'role_label': roleLabel.isEmpty ? null : roleLabel,
      if (section != null) 'section': section.isEmpty ? null : section,
      if (startTime != null) 'start_time': startTime.toUtc().toIso8601String(),
      if (endTime != null) 'end_time': endTime.toUtc().toIso8601String(),
      if (status != null) 'status': status.toDb(),
    };
    if (patch.isEmpty) return;
    final rows = await _client
        .from('shifts')
        .update(patch)
        .eq('id', shiftId)
        .select('id');
    if (rows.isEmpty) {
      await throwForUnappliedUpdate(
        rowExists: () => rowExistsById(_client, 'shifts', shiftId),
        denialMessage: 'Shift update was not applied',
      );
    }
  }

  @override
  Future<void> deleteShift(String shiftId) async {
    await _client.rpc(
      'remove_or_cancel_shift',
      params: {'p_shift_id': shiftId},
    );
  }

  @override
  Future<List<ShiftSwap>> fetchSwapsForVenue(String venueId) async {
    final rows = await fetchAllRows(
      (from, to) => _client
          .from('shift_swaps')
          .select()
          .eq('venue_id', venueId)
          .order('created_at', ascending: false)
          .order('id')
          .range(from, to),
    );

    // Skip unknown-status rows instead of failing the entire list.
    return rows
        .map(ShiftSwap.tryFromJson)
        .whereType<ShiftSwap>()
        .toList(growable: false);
  }

  @override
  Future<Map<String, List<String>>> fetchJobRoles(String venueId) async {
    final rows = await _client.rpc(
      'venue_job_roles',
      params: {'p_venue_id': venueId},
    ) as List<dynamic>;
    return {
      for (final row in rows.cast<Map<String, dynamic>>())
        row['user_id'] as String: [
          for (final r in (row['job_roles'] as List?) ?? const []) '$r',
        ],
    };
  }

  @override
  Future<void> requestSwap({required String shiftId, String? offeredTo}) async {
    await _client.from('shift_swaps').insert({
      'shift_id': shiftId,
      if (offeredTo != null) 'offered_to': offeredTo,
    });
  }

  @override
  Future<void> acceptSwap({
    required String swapId,
    required String accepterUserId,
  }) async {
    final rows = await _client
        .from('shift_swaps')
        .update(
          {'status': 'claimed', 'accepted_by': accepterUserId},
        )
        .eq('id', swapId)
        .eq('status', 'pending')
        .select('id');
    if (rows.isEmpty) {
      await throwForUnappliedUpdate(
        rowExists: () => rowExistsById(_client, 'shift_swaps', swapId),
        denialMessage: 'Swap acceptance was not applied',
      );
    }
  }

  @override
  Future<void> approveSwap(String swapId, {required String claimedBy}) async {
    final rows = await _client
        .from('shift_swaps')
        .update({'status': 'accepted'})
        .eq('id', swapId)
        .eq('status', 'claimed')
        .eq('accepted_by', claimedBy)
        .select('id');
    if (rows.isEmpty) throw const SwapChanged();
  }

  @override
  Future<void> reopenSwap(String swapId, {required String? claimedBy}) async {
    final claim = _client
        .from('shift_swaps')
        .update({'status': 'pending', 'accepted_by': null})
        .eq('id', swapId)
        .eq('status', 'claimed');
    final rows = await (claimedBy == null
            ? claim.isFilter('accepted_by', null)
            : claim.eq('accepted_by', claimedBy))
        .select('id');
    if (rows.isEmpty) throw const SwapChanged();
  }

  @override
  Future<void> cancelSwap(String swapId) async {
    final rows = await _client
        .from('shift_swaps')
        .update({'status': 'cancelled'})
        .eq('id', swapId)
        .select('id');
    if (rows.isEmpty) {
      await throwForUnappliedUpdate(
        rowExists: () => rowExistsById(_client, 'shift_swaps', swapId),
        denialMessage: 'Swap cancellation was not applied',
      );
    }
  }

  @override
  Future<void> declineSwap(String swapId) async {
    final rows = await _client
        .from('shift_swaps')
        .update({'status': 'declined'})
        .eq('id', swapId)
        .select('id');
    if (rows.isEmpty) {
      await throwForUnappliedUpdate(
        rowExists: () => rowExistsById(_client, 'shift_swaps', swapId),
        denialMessage: 'Swap decline was not applied',
      );
    }
  }
}
