import 'package:supabase_flutter/supabase_flutter.dart';
import '../../../core/network/paged_rows.dart';
import '../../../core/network/watch_rows.dart';
import '../domain/editor_table.dart';
import '../domain/floor_plan.dart';
import '../domain/floor_table.dart';

abstract class FloorRepository {
  Future<List<FloorPlan>> getFloorPlans({required String venueId});
  Future<List<FloorTable>> getFloorTables({required String floorPlanId});
  Future<FloorPlan> createFloorPlan({
    required String venueId,
    required String name,
  });
  Future<void> saveLayout({
    required String venueId,
    required String floorPlanId,
    required List<EditorTable> created,
    required List<EditorTable> updated,
    required List<String> removedIds,
    required Map<String, EditorTable> baseLayout,
  });
  Stream<List<FloorTable>> streamFloorTables({required String venueId});
  Future<void> updateTableStatus({
    required String venueId,
    required String tableId,
    required String status,
  });
  Future<String> mergeTables({
    required String venueId,
    required List<String> tableIds,
    int? partySize,
  });
  Future<void> splitTables({
    required String venueId,
    required String mergeGroupId,
  });
  Future<void> assignTables({
    required String venueId,
    required List<String> tableIds,
    required String reservationId,
    String holdType = 'seated',
    DateTime? startsAt,
    DateTime? endsAt,
  });

  /// Moves a party that is already seated, with or without a table, to [tableIds]. A merged
  /// group must be passed whole, as for [assignTables].
  Future<void> moveSeatedReservation({
    required String venueId,
    required List<String> tableIds,
    required String reservationId,
  });
}

class SupabaseFloorRepository implements FloorRepository {
  SupabaseFloorRepository(this._client);

  final SupabaseClient _client;

  @override
  Future<List<FloorPlan>> getFloorPlans({required String venueId}) async {
    final response = await fetchAllRows(
      (from, to) => _client
          .from('floor_plans')
          .select()
          .eq('venue_id', venueId)
          .order('name', ascending: true)
          .order('id')
          .range(from, to),
    );

    return (response as List<dynamic>)
        .map((row) => FloorPlan.fromJson(row as Map<String, dynamic>))
        .toList();
  }

  @override
  Future<List<FloorTable>> getFloorTables({required String floorPlanId}) async {
    final response = await fetchAllRows(
      (from, to) => _client
          .from('floor_tables')
          .select()
          .eq('floor_plan_id', floorPlanId)
          .order('label', ascending: true)
          .order('id')
          .range(from, to),
    );

    return (response as List<dynamic>)
        .map((row) => FloorTable.fromJson(row as Map<String, dynamic>))
        .toList();
  }

  @override
  Future<FloorPlan> createFloorPlan({
    required String venueId,
    required String name,
  }) async {
    final row = await _client
        .from('floor_plans')
        .insert({'venue_id': venueId, 'name': name})
        .select()
        .single();
    return FloorPlan.fromJson(row);
  }

  @override
  Future<void> saveLayout({
    required String venueId,
    required String floorPlanId,
    required List<EditorTable> created,
    required List<EditorTable> updated,
    required List<String> removedIds,
    required Map<String, EditorTable> baseLayout,
  }) async {
    // One transaction server-side: every change goes live or none do
    // (supabase/migrations/20261006150753_floor_layout_managers_and_atomic_publish.sql).
    await _client.rpc(
      'save_floor_layout_checked',
      params: {
        'p_venue_id': venueId,
        'p_floor_plan_id': floorPlanId,
        'p_created': [for (final t in created) t.toLayoutColumns()],
        'p_updated': [
          for (final t in updated) {'id': t.id, ...t.toLayoutColumns()},
        ],
        'p_removed': removedIds,
        'p_expected': [
          for (final id in [...removedIds, ...updated.map((t) => t.id)])
            {'id': id, ...baseLayout[id]!.toLayoutColumns()},
        ],
      },
    );
  }

  @override
  Stream<List<FloorTable>> streamFloorTables({required String venueId}) {
    return watchRows(
      _client,
      table: 'floor_tables',
      column: 'venue_id',
      value: venueId,
      load: () async {
        final rows = await fetchAllRows(
          (from, to) => _client
              .from('floor_tables')
              .select()
              .eq('venue_id', venueId)
              .order('label', ascending: true)
              .order('id')
              .range(from, to),
        );
        return rows.map(FloorTable.fromJson).toList();
      },
    );
  }

  @override
  Future<void> updateTableStatus({
    required String venueId,
    required String tableId,
    required String status,
  }) async {
    await _client.rpc(
      'update_floor_table_status',
      params: {
        'p_venue_id': venueId,
        'p_table_id': tableId,
        'p_status': status,
      },
    );
  }

  @override
  Future<String> mergeTables({
    required String venueId,
    required List<String> tableIds,
    int? partySize,
  }) async {
    final result = await _client.rpc(
      'merge_floor_tables',
      params: {
        'p_venue_id': venueId,
        'p_table_ids': tableIds,
        if (partySize != null) 'p_party_size': partySize,
      },
    );
    return result as String;
  }

  @override
  Future<void> splitTables({
    required String venueId,
    required String mergeGroupId,
  }) async {
    await _client.rpc(
      'split_floor_tables',
      params: {
        'p_venue_id': venueId,
        'p_merge_group_id': mergeGroupId,
      },
    );
  }

  @override
  Future<void> assignTables({
    required String venueId,
    required List<String> tableIds,
    required String reservationId,
    String holdType = 'seated',
    DateTime? startsAt,
    DateTime? endsAt,
  }) async {
    await _client.rpc(
      'assign_tables_to_reservation',
      params: {
        'p_venue_id': venueId,
        'p_table_ids': tableIds,
        'p_reservation_id': reservationId,
        'p_hold_type': holdType,
        // The hold's window should be the booking's, not "now": a later booking needs its own
        // start time for the database to treat it as a later hold. Omitted = server default
        // (starting now, 90 minutes).
        if (startsAt != null) 'p_starts_at': startsAt.toUtc().toIso8601String(),
        if (endsAt != null) 'p_ends_at': endsAt.toUtc().toIso8601String(),
      },
    );
  }

  @override
  Future<void> moveSeatedReservation({
    required String venueId,
    required List<String> tableIds,
    required String reservationId,
  }) async {
    await _client.rpc(
      'move_seated_reservation',
      params: {
        'p_venue_id': venueId,
        'p_table_ids': tableIds,
        'p_reservation_id': reservationId,
      },
    );
  }
}
