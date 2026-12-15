import 'package:supabase_flutter/supabase_flutter.dart';

import '../domain/floor_studio.dart';

abstract class FloorStudioRepository {
  Future<List<FloorStudioLayout>> getLayouts({required String venueId});
  Future<void> saveLayout(FloorStudioLayout layout);

  /// Headcount on the reservation linked to a banquet order, or null if none.
  Future<int?> reservationPartySizeForBeo({required String beoId});
}

class SupabaseFloorStudioRepository implements FloorStudioRepository {
  SupabaseFloorStudioRepository(this._client);

  final SupabaseClient _client;

  @override
  Future<List<FloorStudioLayout>> getLayouts({required String venueId}) async {
    final rows = await _client
        .from('floor_plan_studio_layouts')
        .select()
        .eq('venue_id', venueId);
    return rows.map((row) {
      try {
        return FloorStudioLayout.fromJson(row);
      } on FormatException catch (error) {
        return _unreadableLayout(row, error.message);
      } on TypeError {
        return _unreadableLayout(row, 'Saved layout data is invalid.');
      }
    }).toList();
  }

  FloorStudioLayout _unreadableLayout(
    Map<String, dynamic> row,
    String message,
  ) =>
      FloorStudioLayout(
        id: row['id'] as String,
        venueId: row['venue_id'] as String,
        floorPlanId: row['floor_plan_id'] as String,
        widthFeet: 0,
        depthFeet: 0,
        verified: false,
        loadError:
            '$message Ask a manager to repair the saved data before editing.',
      );

  @override
  Future<void> saveLayout(FloorStudioLayout layout) async {
    final table = _client.from('floor_plan_studio_layouts');
    const stale = 'This layout changed. Reload it before saving.';
    if (layout.id == null) {
      try {
        await table.insert(layout.toUpsertJson());
      } on PostgrestException catch (error) {
        if (error.code == '23505') throw const FormatException(stale);
        rethrow;
      }
      return;
    }
    final version = layout.updatedAt;
    if (version == null) throw const FormatException(stale);
    final expectedVersion = version.toUtc().toIso8601String();
    final updated = await table
        .update(layout.toUpsertJson())
        .eq('id', layout.id!)
        .eq('venue_id', layout.venueId)
        .eq('updated_at', expectedVersion)
        .select('id')
        .maybeSingle();
    if (updated != null) return;
    // Distinguish true OCC (row moved) from RLS / missing-row denials so the UI
    // does not keep asking the person to "reload" a permission failure.
    final existing = await table
        .select('id, updated_at')
        .eq('id', layout.id!)
        .eq('venue_id', layout.venueId)
        .maybeSingle();
    if (existing == null) {
      throw const PostgrestException(
        message: 'Layout save was not applied',
        code: '42501',
      );
    }
    // Compare instants, not strings: PostgREST returns `+00:00` offsets and its own
    // fractional-second width, so the text never matches Dart's `...Z` form.
    final existingAt =
        DateTime.tryParse(existing['updated_at'] as String? ?? '');
    if (existingAt == null || !existingAt.isAtSameMomentAs(version)) {
      throw const FormatException(stale);
    }
    throw const PostgrestException(
      message: 'Layout save was not applied',
      code: '42501',
    );
  }

  @override
  Future<int?> reservationPartySizeForBeo({required String beoId}) async {
    final row = await _client
        .from('reservations')
        .select('party_size')
        .eq('beo_id', beoId)
        .maybeSingle();
    return (row?['party_size'] as num?)?.toInt();
  }
}
