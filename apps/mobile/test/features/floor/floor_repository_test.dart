import 'dart:convert';

import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:supabase_flutter/supabase_flutter.dart';
import 'package:venuewrangler_mobile/features/floor/data/floor_repository.dart';

void main() {
  test('moving a seated party sends every table to move_seated_reservation',
      () async {
    final requests = <http.Request>[];
    final client = SupabaseClient(
      'https://floor.test',
      'public-test-key',
      httpClient: MockClient((r) async {
        requests.add(r);
        return http.Response('', 204, request: r);
      }),
    );
    addTearDown(client.dispose);

    await SupabaseFloorRepository(client).moveSeatedReservation(
      venueId: 'venue-1',
      tableIds: ['t1', 't2'],
      reservationId: 'r1',
    );

    final request = requests.single;
    expect(request.url.path, '/rest/v1/rpc/move_seated_reservation');
    expect(jsonDecode(request.body), {
      'p_venue_id': 'venue-1',
      'p_table_ids': ['t1', 't2'],
      'p_reservation_id': 'r1',
    });
  });
}
