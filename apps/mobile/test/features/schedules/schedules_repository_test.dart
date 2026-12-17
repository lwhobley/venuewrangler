import 'dart:convert';

import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:supabase_flutter/supabase_flutter.dart';
import 'package:venuewrangler_mobile/features/schedules/data/schedules_repository.dart';

/// A Supabase client whose REST calls are answered by [respond] and recorded in [requests].
SupabaseClient _supabase(
  List<http.Request> requests,
  http.Response Function(http.Request r) respond,
) {
  final client = SupabaseClient(
    'https://schedules.test',
    'public-test-key',
    httpClient: MockClient((r) async {
      requests.add(r);
      return respond(r);
    }),
  );
  addTearDown(client.dispose);
  return client;
}

http.Response _json(http.Request r, Object? body) => http.Response(
      jsonEncode(body),
      200,
      request: r,
      headers: {'content-type': 'application/json'},
    );

void main() {
  test('updateShift: an emptied role is stored as null, like the section',
      () async {
    final requests = <http.Request>[];
    final repo = SupabaseSchedulesRepository(
      _supabase(requests, (r) => _json(r, {'id': 'shift-1'})),
    );

    await repo.updateShift(shiftId: 'shift-1', roleLabel: '', section: '');

    expect(requests.single.method, 'PATCH');
    expect(
      jsonDecode(requests.single.body),
      {'role_label': null, 'section': null},
    );
  });

  test('fetchSwapsForVenue reads past the first page in a stable order',
      () async {
    final requests = <http.Request>[];
    final repo = SupabaseSchedulesRepository(
      _supabase(requests, (r) {
        final offset = int.parse(r.url.queryParameters['offset']!);
        return _json(r, [
          for (var i = offset; i < (offset == 0 ? 500 : 503); i++)
            {
              'id': 'swap-$i',
              'venue_id': 'venue-1',
              'shift_id': 'shift-$i',
              'requested_by': 'user-1',
              'status': 'cancelled',
            },
        ]);
      }),
    );

    final swaps = await repo.fetchSwapsForVenue('venue-1');

    expect(swaps, hasLength(503));
    expect(swaps.last.id, 'swap-502');
    expect(
      requests.map((r) => r.url.queryParameters['offset']),
      ['0', '500'],
    );
    expect(requests.first.url.queryParameters['limit'], '500');
    expect(
      requests.first.url.queryParameters['order'],
      'created_at.desc.nullslast,id.desc.nullslast',
    );
  });

  test('a shift with a status this app does not know is left out of the list',
      () async {
    Map<String, dynamic> row(String id, String status) => {
          'id': id,
          'venue_id': 'venue-1',
          'start_time': '2026-10-05T18:00:00Z',
          'end_time': '2026-10-05T22:00:00Z',
          'status': status,
        };
    final repo = SupabaseSchedulesRepository(
      _supabase(
        [],
        (r) => _json(r, [
          row('shift-1', 'scheduled'),
          row('shift-2', 'on_hold'),
          row('shift-3', 'cancelled'),
        ]),
      ),
    );

    final shifts = await repo.fetchShiftsForVenue('venue-1');

    expect(shifts.map((s) => s.id), ['shift-1', 'shift-3']);
  });

  test('a swap with a status this app does not know is left out of the list',
      () async {
    Map<String, dynamic> row(String id, String status) => {
          'id': id,
          'venue_id': 'venue-1',
          'shift_id': 'shift-1',
          'requested_by': 'user-1',
          'status': status,
        };
    final repo = SupabaseSchedulesRepository(
      _supabase(
        [],
        (r) => _json(r, [
          row('swap-1', 'pending'),
          row('swap-2', 'escalated'),
          row('swap-3', 'claimed'),
        ]),
      ),
    );

    final swaps = await repo.fetchSwapsForVenue('venue-1');

    expect(swaps.map((s) => s.id), ['swap-1', 'swap-3']);
  });

  test('a shift is inserted under the caller\'s request ID', () async {
    final requests = <http.Request>[];
    final repo = SupabaseSchedulesRepository(
      _supabase(requests, (r) => _json(r, jsonDecode(r.body))),
    );

    await repo.createShift(
      requestId: 'request-1',
      venueId: 'venue-1',
      startTime: DateTime.utc(2026, 10, 5, 18),
      endTime: DateTime.utc(2026, 10, 5, 22),
    );

    expect(requests.single.url.path, '/rest/v1/shifts');
    expect(jsonDecode(requests.single.body), containsPair('id', 'request-1'));
  });
}
