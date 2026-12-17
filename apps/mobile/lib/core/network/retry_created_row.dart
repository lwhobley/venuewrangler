import 'package:supabase_flutter/supabase_flutter.dart';
import 'package:uuid/uuid.dart';

import '../errors/transport_failure.dart';

/// Retries an ambiguous create once using the same primary key. A duplicate is
/// success only when the row with that key is visible in the original venue.
Future<Map<String, dynamic>> createVenueRow(
  SupabaseClient client,
  String table,
  Map<String, dynamic> values, {
  String? requestId,
}) async {
  final id = requestId ?? const Uuid().v4();
  final row = {...values, 'id': id};
  Future<Map<String, dynamic>> insert() =>
      client.from(table).insert(row).select().single();
  try {
    return await insert();
  } catch (error) {
    if (isTransportFailure(error)) {
      try {
        return await insert();
      } on PostgrestException catch (retryError) {
        if (retryError.code != '23505') rethrow;
      }
    } else if (error is! PostgrestException || error.code != '23505') {
      rethrow;
    }
    final existing = await client
        .from(table)
        .select()
        .eq('id', id)
        .eq('venue_id', values['venue_id'] as String)
        .maybeSingle();
    if (existing == null) rethrow;
    for (final entry in values.entries) {
      final stored = existing[entry.key];
      final requested = entry.value;
      if (stored == requested) continue;
      if ((entry.key.endsWith('_time') ||
              entry.key.endsWith('_at') ||
              entry.key.endsWith('_date')) &&
          stored is String &&
          requested is String &&
          DateTime.tryParse(stored)
                  ?.isAtSameMomentAs(DateTime.parse(requested)) ==
              true) {
        continue;
      }
      throw const PostgrestException(
        message:
            'The earlier request was already saved with different details. Refresh the list.',
        code: '23505',
      );
    }
    return existing;
  }
}
