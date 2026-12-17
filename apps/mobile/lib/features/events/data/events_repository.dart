import 'package:supabase_flutter/supabase_flutter.dart';

import '../../../core/network/retry_created_row.dart';
import '../../../core/errors/unapplied_update.dart';

import '../domain/event.dart';

/// As with the other Phase 2/3 repositories, RLS is the actual authority (see
/// supabase/migrations/20261002180000_events_schema.sql) — this class does not duplicate role
/// checks.
abstract interface class EventsRepository {
  Future<List<VenueEvent>> fetchEventsForVenue(String venueId);

  Future<void> createEvent({
    String? requestId,
    required String venueId,
    required String name,
    required DateTime startTime,
    required DateTime endTime,
    String? notes,
  });

  Future<void> updateStatus(String eventId, EventStatus status);

  Future<void> deleteEvent(String eventId);
}

class SupabaseEventsRepository implements EventsRepository {
  const SupabaseEventsRepository(this._client);

  final SupabaseClient _client;

  @override
  Future<List<VenueEvent>> fetchEventsForVenue(String venueId) async {
    const pageSize = 500;
    final events = <VenueEvent>[];
    for (var offset = 0;; offset += pageSize) {
      final rows = await _client
          .from('events')
          .select()
          .eq('venue_id', venueId)
          .order('start_time')
          .order('id')
          .range(offset, offset + pageSize - 1);
      // Skip unknown-status rows instead of failing the entire list.
      events.addAll(rows.map(VenueEvent.tryFromJson).whereType<VenueEvent>());
      if (rows.length < pageSize) return events;
    }
  }

  @override
  Future<void> createEvent({
    String? requestId,
    required String venueId,
    required String name,
    required DateTime startTime,
    required DateTime endTime,
    String? notes,
  }) async {
    await createVenueRow(
      _client,
      'events',
      {
        'venue_id': venueId,
        'name': name,
        'start_time': startTime.toUtc().toIso8601String(),
        'end_time': endTime.toUtc().toIso8601String(),
        if (notes != null) 'notes': notes,
      },
      requestId: requestId,
    );
  }

  @override
  Future<void> updateStatus(String eventId, EventStatus status) async {
    final row = await _client
        .from('events')
        .update({'status': status.toDb()})
        .eq('id', eventId)
        .select('id')
        .maybeSingle();
    if (row == null) {
      await throwForUnappliedUpdate(
        rowExists: () => rowExistsById(_client, 'events', eventId),
        denialMessage: 'Event update was not applied',
      );
    }
  }

  @override
  Future<void> deleteEvent(String eventId) async {
    final row = await _client
        .from('events')
        .delete()
        .eq('id', eventId)
        .select('id')
        .maybeSingle();
    if (row == null) {
      await throwForUnappliedUpdate(
        rowExists: () => rowExistsById(_client, 'events', eventId),
        denialMessage: 'Event deletion was not applied',
      );
    }
  }
}
