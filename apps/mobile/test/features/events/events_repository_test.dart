import 'dart:convert';

import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:supabase_flutter/supabase_flutter.dart';
import 'package:venuewrangler_mobile/features/events/data/events_repository.dart';

Map<String, dynamic> _row(String id, String status) => {
      'id': id,
      'venue_id': 'venue-1',
      'name': 'Event $id',
      'start_time': '2026-10-05T18:00:00Z',
      'end_time': '2026-10-05T22:00:00Z',
      'status': status,
    };

void main() {
  test('an event with a status this app does not know is left out of the list',
      () async {
    final client = SupabaseClient(
      'https://events.test',
      'public-test-key',
      httpClient: MockClient(
        (r) async => http.Response(
          jsonEncode([
            _row('event-1', 'planned'),
            _row('event-2', 'postponed'),
            _row('event-3', 'confirmed'),
          ]),
          200,
          request: r,
          headers: {'content-type': 'application/json'},
        ),
      ),
    );
    addTearDown(client.dispose);

    final events =
        await SupabaseEventsRepository(client).fetchEventsForVenue('venue-1');

    expect(events.map((e) => e.id), ['event-1', 'event-3']);
  });
}
