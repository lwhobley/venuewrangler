import 'package:supabase_flutter/supabase_flutter.dart';

import '../../../core/errors/app_error.dart';
import '../domain/staff_availability.dart';

abstract interface class AvailabilityRepository {
  /// Lists the current user's availability entries for [venueId] within
  /// `[fromDate, toDate]` (inclusive).
  Future<List<StaffAvailability>> listMyAvailability({
    required String venueId,
    required DateTime fromDate,
    required DateTime toDate,
  });

  /// Lists all staff availability entries for [venueId] within
  /// `[fromDate, toDate]` (inclusive). Requires supervisor/manager/admin role.
  Future<List<StaffAvailability>> listVenueAvailability({
    required String venueId,
    String? staffId,
    required DateTime fromDate,
    required DateTime toDate,
  });

  /// Creates or updates the current user's availability for a single date.
  Future<StaffAvailability> upsertDay({
    required String venueId,
    required DateTime date,
    required AvailabilityStatus status,
    int? startMinute,
    int? endMinute,
    String notes = '',
  });

  /// Removes the current user's availability entry for a single date.
  Future<void> clearDay({
    required String venueId,
    required DateTime date,
  });
}

class SupabaseAvailabilityRepository implements AvailabilityRepository {
  SupabaseAvailabilityRepository(this._client);

  final SupabaseClient _client;

  String _requireUserId() {
    final userId = _client.auth.currentUser?.id;
    if (userId == null) {
      throw const AuthError('Sign in to update your availability.');
    }
    return userId;
  }

  @override
  Future<List<StaffAvailability>> listMyAvailability({
    required String venueId,
    required DateTime fromDate,
    required DateTime toDate,
  }) async {
    final userId = _requireUserId();
    final rows = await _client
        .from('staff_availability')
        .select()
        .eq('venue_id', venueId)
        .eq('user_id', userId)
        .gte('availability_date', formatIsoDate(fromDate))
        .lte('availability_date', formatIsoDate(toDate))
        .order('availability_date', ascending: true);

    return rows
        .map(
          (row) => StaffAvailability.tryFromJson(
            Map<String, dynamic>.from(row as Map),
          ),
        )
        .whereType<StaffAvailability>()
        .toList(growable: false);
  }

  @override
  Future<List<StaffAvailability>> listVenueAvailability({
    required String venueId,
    String? staffId,
    required DateTime fromDate,
    required DateTime toDate,
  }) async {
    const pageSize = 500;
    final fromIso = formatIsoDate(fromDate);
    final toIso = formatIsoDate(toDate);
    final entries = <StaffAvailability>[];
    for (var offset = 0;; offset += pageSize) {
      var query = _client
          .from('staff_availability')
          .select()
          .eq('venue_id', venueId)
          .gte('availability_date', fromIso)
          .lte('availability_date', toIso);
      if (staffId != null) query = query.eq('user_id', staffId);

      final rows = await query
          .order('availability_date')
          .order('user_id')
          .range(offset, offset + pageSize - 1);
      entries.addAll(
        rows.map(StaffAvailability.tryFromJson).whereType<StaffAvailability>(),
      );
      if (rows.length < pageSize) return entries;
    }
  }

  @override
  Future<StaffAvailability> upsertDay({
    required String venueId,
    required DateTime date,
    required AvailabilityStatus status,
    int? startMinute,
    int? endMinute,
    String notes = '',
  }) async {
    final userId = _requireUserId();
    final isUnavailable = status == AvailabilityStatus.unavailable;
    final trimmedNotes = notes.trim();
    if (trimmedNotes.length > 300) {
      throw const UnknownError('Notes must be 300 characters or fewer.');
    }
    if (!isUnavailable && (startMinute != null || endMinute != null)) {
      // Mirrors the database checks: the end may run into the next morning (up to 2880),
      // but a window is at most 24 hours.
      if (startMinute == null ||
          endMinute == null ||
          startMinute < 0 ||
          startMinute >= 1440 ||
          endMinute <= startMinute ||
          endMinute > 2880 ||
          endMinute - startMinute > 1440) {
        throw const UnknownError('End time must be after start time.');
      }
    }

    final row = await _client
        .from('staff_availability')
        .upsert(
          {
            'venue_id': venueId,
            'user_id': userId,
            'availability_date': formatIsoDate(date),
            'status': status.toDb(),
            'start_minute': isUnavailable ? null : startMinute,
            'end_minute': isUnavailable ? null : endMinute,
            'notes': trimmedNotes,
          },
          onConflict: 'venue_id,user_id,availability_date',
        )
        .select()
        .single();

    final parsed = StaffAvailability.tryFromJson(
      Map<String, dynamic>.from(row),
    );
    if (parsed == null) {
      throw const UnknownError('Could not read the saved availability.');
    }
    return parsed;
  }

  @override
  Future<void> clearDay({
    required String venueId,
    required DateTime date,
  }) async {
    final userId = _requireUserId();
    final day = formatIsoDate(date);
    final row = await _client
        .from('staff_availability')
        .delete()
        .eq('venue_id', venueId)
        .eq('user_id', userId)
        .eq('availability_date', day)
        .select('id')
        .maybeSingle();
    if (row != null) return;
    // Idempotent when the day was already empty; fail when a matching row remains
    // (RLS denied the delete).
    final remaining = await _client
        .from('staff_availability')
        .select('id')
        .eq('venue_id', venueId)
        .eq('user_id', userId)
        .eq('availability_date', day)
        .maybeSingle();
    if (remaining != null) {
      throw const PostgrestException(
        message: 'Availability clear was not applied',
        code: '42501',
      );
    }
  }
}
