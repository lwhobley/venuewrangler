import 'package:supabase_flutter/supabase_flutter.dart';

import '../../../core/errors/unapplied_update.dart';
import '../../../core/network/paged_rows.dart';
import '../../../core/network/retry_created_row.dart';

import '../domain/staff_request.dart';

abstract interface class StaffRequestsRepository {
  Future<List<StaffRequest>> fetchRequestsForVenue(String venueId);

  Future<void> createRequest({
    String? requestId,
    required String venueId,
    required StaffRequestKind kind,
    required String title,
    String details = '',
    String? requestedForDate,
    String? requestedRangeStart,
    String? requestedRangeEnd,
    String? requestedShiftId,
  });

  Future<void> cancelRequest(String requestId);

  Future<void> reviewRequest({
    required String requestId,
    required StaffRequestStatus status,
    String? responseNotes,
  });
}

class SupabaseStaffRequestsRepository implements StaffRequestsRepository {
  const SupabaseStaffRequestsRepository(this._client);

  final SupabaseClient _client;

  @override
  Future<List<StaffRequest>> fetchRequestsForVenue(String venueId) async {
    final rows = await fetchAllRows(
      (from, to) => _client
          .from('staff_requests')
          .select()
          .eq('venue_id', venueId)
          .order('created_at', ascending: false)
          .order('id')
          .range(from, to),
    );

    // Skip unknown kind/status rows instead of failing the entire list.
    return rows
        .map(StaffRequest.tryFromJson)
        .whereType<StaffRequest>()
        .toList(growable: false);
  }

  @override
  Future<void> createRequest({
    String? requestId,
    required String venueId,
    required StaffRequestKind kind,
    required String title,
    String details = '',
    String? requestedForDate,
    String? requestedRangeStart,
    String? requestedRangeEnd,
    String? requestedShiftId,
  }) async {
    await createVenueRow(
      _client,
      'staff_requests',
      {
        'venue_id': venueId,
        'kind': kind.toDb(),
        'title': title,
        'details': details,
        if (requestedForDate != null) 'requested_for_date': requestedForDate,
        if (requestedRangeStart != null)
          'requested_range_start': requestedRangeStart,
        if (requestedRangeEnd != null) 'requested_range_end': requestedRangeEnd,
        if (requestedShiftId != null) 'requested_shift_id': requestedShiftId,
      },
      requestId: requestId,
    );
  }

  @override
  Future<void> cancelRequest(String requestId) async {
    final row = await _client
        .from('staff_requests')
        .update({'status': 'cancelled'})
        .eq('id', requestId)
        .select('id')
        .maybeSingle();
    if (row == null) {
      await throwForUnappliedUpdate(
        rowExists: () => rowExistsById(_client, 'staff_requests', requestId),
        denialMessage: 'Request cancellation was not applied',
      );
    }
  }

  @override
  Future<void> reviewRequest({
    required String requestId,
    required StaffRequestStatus status,
    String? responseNotes,
  }) async {
    final row = await _client
        .from('staff_requests')
        .update({
          'status': status.toDb(),
          if (responseNotes != null && responseNotes.isNotEmpty)
            'response_notes': responseNotes,
        })
        .eq('id', requestId)
        .select('id')
        .maybeSingle();
    if (row == null) {
      await throwForUnappliedUpdate(
        rowExists: () => rowExistsById(_client, 'staff_requests', requestId),
        denialMessage: 'Request review was not applied',
      );
    }
  }
}
