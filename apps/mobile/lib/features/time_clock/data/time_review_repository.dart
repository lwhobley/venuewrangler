import 'package:supabase_flutter/supabase_flutter.dart';

import '../../../core/network/paged_rows.dart';
import '../domain/time_entry.dart';

class TimeReviewRepository {
  const TimeReviewRepository(this.client);
  final SupabaseClient client;

  Future<List<TimeEntry>> entries(
    String venueId,
    DateTime from,
    DateTime to,
  ) async {
    final entries = <TimeEntry>[];
    for (var offset = 0;; offset += 500) {
      final rows = await client
          .from('time_entries')
          .select()
          .eq('venue_id', venueId)
          .gte('clock_in_at', from.toUtc().toIso8601String())
          .lt('clock_in_at', to.toUtc().toIso8601String())
          .order('clock_in_at', ascending: true)
          .order('id')
          .range(offset, offset + 499);
      entries.addAll(rows.map(TimeEntry.fromJson));
      if (rows.length < 500) return entries;
    }
  }

  /// Everyone with hours in the period, including people who have since left the team. The
  /// name is null for someone who never set one.
  Future<Map<String, String?>> people(
    String venueId,
    DateTime from,
    DateTime to,
  ) async {
    final rows = await fetchAllRows(
      (first, last) => client
          .rpc<List<Map<String, dynamic>>>(
            'time_review_people',
            params: _period(venueId, from, to),
          )
          .order('user_id', ascending: true)
          .range(first, last),
    );
    return {
      for (final row in rows)
        row['user_id'] as String: row['display_name'] as String?,
    };
  }

  /// Hours kept from accounts that were deleted, and the name on each one's wage record.
  Future<List<({TimeEntry entry, String? name})>> retained(
    String venueId,
    DateTime from,
    DateTime to,
  ) async {
    final rows = await fetchAllRows(
      (first, last) => client
          .rpc<List<Map<String, dynamic>>>(
            'retained_time_review',
            params: _period(venueId, from, to),
          )
          .order('clock_in_at', ascending: true)
          .order('id', ascending: true)
          .range(first, last),
    );
    return [
      for (final row in rows)
        (
          entry: TimeEntry.fromJson({
            'id': row['id'],
            'organization_id': '',
            'venue_id': venueId,
            'user_id': row['person'],
            'clock_in_at': row['clock_in_at'],
            'clock_out_at': row['clock_out_at'],
            'breaks': row['breaks'],
            'created_at': row['clock_in_at'],
            'updated_at': row['clock_in_at'],
          }),
          name: row['display_name'] as String?,
        ),
    ];
  }

  Map<String, dynamic> _period(String venueId, DateTime from, DateTime to) => {
        'p_venue_id': venueId,
        'p_from': from.toUtc().toIso8601String(),
        'p_to': to.toUtc().toIso8601String(),
      };

  /// Corrects [entry] as it was shown. Refused if it has changed since. A null [out] or
  /// [breaks] leaves that part alone.
  Future<void> correct(
    TimeEntry entry, {
    DateTime? out,
    List<TimeBreak>? breaks,
    required String reason,
  }) async {
    await client.rpc(
      'correct_time_entry',
      params: {
        'p_entry_id': entry.id,
        if (out != null) 'p_clock_out_at': out.toUtc().toIso8601String(),
        if (breaks != null) 'p_breaks': [for (final b in breaks) b.toJson()],
        'p_reason': reason,
        'p_expected_updated_at': entry.updatedAt.toUtc().toIso8601String(),
      },
    );
  }
}

/// A month of hours: every punch, oldest first, with the names to show.
class TimeReview {
  const TimeReview({
    required this.entries,
    required this.names,
    this.deletedAccounts = const {},
  });

  final List<TimeEntry> entries;
  final Map<String, String> names;

  /// IDs of [entries] whose account was deleted. They cannot be corrected.
  final Set<String> deletedAccounts;
}

String hoursCsv(
  List<TimeEntry> entries,
  Map<String, String> names,
  String Function(DateTime) format,
) {
  String cell(String value) {
    final safe = RegExp(r'^[=+@\-\t\r]').hasMatch(value) ? "'$value" : value;
    return '"${safe.replaceAll('"', '""')}"';
  }

  return [
    'Name,User ID,Clock in,Clock out,Unpaid break hours,Worked hours,Status',
    for (final e in entries)
      [
        names[e.userId] ?? 'Team member',
        e.userId,
        format(e.clockInAt),
        e.clockOutAt == null ? '' : format(e.clockOutAt!),
        _hours(e.unpaidBreakDuration),
        _hours(e.workedDuration),
        '${e.isOpen ? 'Open - provisional' : 'Closed'}'
            '${e.hasOverlappingBreaks ? ' - breaks overlap, check' : ''}',
      ].map(cell).join(','),
  ].join('\r\n');
}

String _hours(Duration d) =>
    (d.inMicroseconds / Duration.microsecondsPerHour).toStringAsFixed(2);
