import 'dart:convert';

import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:supabase_flutter/supabase_flutter.dart';
import 'package:venuewrangler_mobile/core/network/retry_created_row.dart';

/// A server on which the row [saved] already exists under its id: every insert is refused
/// as a duplicate and reads return the row. The first insert's reply is lost when
/// [loseFirstReply] is set. A null [saved] means the duplicate is not visible to the caller.
SupabaseClient _client(
  List<http.Request> requests, {
  required Map<String, dynamic>? saved,
  bool loseFirstReply = false,
}) {
  final client = SupabaseClient(
    'https://created.test',
    'public-test-key',
    httpClient: MockClient((r) async {
      requests.add(r);
      if (r.method == 'POST') {
        if (loseFirstReply && requests.length == 1) {
          throw http.ClientException('Connection closed before the reply');
        }
        return http.Response(
          jsonEncode({
            'code': '23505',
            'message': 'duplicate key value violates unique constraint',
            'details': null,
            'hint': null,
          }),
          409,
          request: r,
          headers: {'content-type': 'application/json'},
        );
      }
      return http.Response(
        jsonEncode([if (saved != null) saved]),
        200,
        request: r,
        headers: {'content-type': 'application/json'},
      );
    }),
  );
  addTearDown(client.dispose);
  return client;
}

void main() {
  test('a create whose reply was lost is not inserted twice', () async {
    final requests = <http.Request>[];
    final client = _client(
      requests,
      loseFirstReply: true,
      saved: {
        'id': 'request-1',
        'venue_id': 'venue-1',
        'title': 'Restock ice',
        // The database returns timestamps in its own format.
        'due_at': '2026-10-05T18:00:00+00:00',
      },
    );

    final row = await createVenueRow(
      client,
      'operational_tasks',
      {
        'venue_id': 'venue-1',
        'title': 'Restock ice',
        'due_at': DateTime.utc(2026, 10, 5, 18).toIso8601String(),
      },
      requestId: 'request-1',
    );

    expect(row['id'], 'request-1');
    expect(requests.map((r) => r.method), ['POST', 'POST', 'GET']);
    // Both attempts carry the same row id, and the row is looked up in its venue.
    for (final r in requests.take(2)) {
      expect(jsonDecode(r.body), containsPair('id', 'request-1'));
    }
    expect(requests.last.url.queryParameters['id'], 'eq.request-1');
    expect(requests.last.url.queryParameters['venue_id'], 'eq.venue-1');
  });

  test('a later attempt with the same request ID returns the saved row',
      () async {
    final requests = <http.Request>[];
    final client = _client(
      requests,
      saved: {
        'id': 'request-1',
        'venue_id': 'venue-1',
        'event_name': 'Gala',
        'event_date': '2026-10-05T18:00:00+00:00',
      },
    );

    final row = await createVenueRow(
      client,
      'crm_beos',
      {
        'venue_id': 'venue-1',
        'event_name': 'Gala',
        'event_date': DateTime.utc(2026, 10, 5, 18).toIso8601String(),
      },
      requestId: 'request-1',
    );

    expect(row['event_name'], 'Gala');
    expect(requests.map((r) => r.method), ['POST', 'GET']);
  });

  test('a saved row with different details is not taken for this request',
      () async {
    final client = _client(
      [],
      saved: {
        'id': 'request-1',
        'venue_id': 'venue-1',
        'title': 'Restock ice',
        'due_at': '2026-10-06T18:00:00+00:00',
      },
    );

    await expectLater(
      createVenueRow(
        client,
        'operational_tasks',
        {
          'venue_id': 'venue-1',
          'title': 'Restock ice',
          'due_at': DateTime.utc(2026, 10, 5, 18).toIso8601String(),
        },
        requestId: 'request-1',
      ),
      throwsA(
        isA<PostgrestException>().having(
          (e) => e.message,
          'message',
          contains('different details'),
        ),
      ),
    );
  });

  test('a duplicate the caller cannot see in the venue stays an error',
      () async {
    final client = _client([], saved: null);

    await expectLater(
      createVenueRow(
        client,
        'operational_tasks',
        {'venue_id': 'venue-1', 'title': 'Restock ice'},
        requestId: 'request-1',
      ),
      throwsA(
        isA<PostgrestException>().having((e) => e.code, 'code', '23505'),
      ),
    );
  });
}
