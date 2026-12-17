import 'dart:convert';

import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:supabase_flutter/supabase_flutter.dart';
import 'package:venuewrangler_mobile/features/incidents/data/incidents_repository.dart';

Map<String, dynamic> _row(int i) => {
      'id': 'incident-$i',
      'venue_id': 'venue-1',
      'organization_id': 'org-1',
      'title': 'Incident $i',
      'severity': 'low',
      'status': 'open',
      'created_at': '2026-01-01T00:00:00Z',
    };

void main() {
  test(
      'reads every incident past the API row cap, page by page in a stable '
      'order', () async {
    const total = 1201;
    final requests = <http.Request>[];
    final client = SupabaseClient(
      'https://incidents.test',
      'public-test-key',
      httpClient: MockClient((r) async {
        requests.add(r);
        final offset = int.parse(r.url.queryParameters['offset'] ?? '0');
        final limit = int.parse(r.url.queryParameters['limit']!);
        return http.Response(
          jsonEncode([
            for (var i = offset; i < offset + limit && i < total; i++) _row(i),
          ]),
          200,
          request: r,
          headers: {'content-type': 'application/json'},
        );
      }),
    );
    addTearDown(client.dispose);

    final incidents = await SupabaseIncidentsRepository(client)
        .fetchIncidentsForVenue('venue-1');

    expect(incidents, hasLength(total));
    expect(incidents.last.id, 'incident-${total - 1}');
    expect(requests, hasLength(3));
    for (final r in requests) {
      expect(r.url.queryParameters['venue_id'], 'eq.venue-1');
      // Newest first; id breaks ties so rows cannot repeat or go missing between pages.
      expect(
        r.url.queryParameters['order'],
        'created_at.desc.nullslast,id.desc.nullslast',
      );
    }
  });

  test(
      'an incident with a severity or status this app does not know is left '
      'out of the list', () async {
    final client = SupabaseClient(
      'https://incidents.test',
      'public-test-key',
      httpClient: MockClient(
        (r) async => http.Response(
          jsonEncode([
            _row(0),
            {..._row(1), 'status': 'escalated'},
            {..._row(2), 'severity': 'catastrophic'},
            _row(3),
          ]),
          200,
          request: r,
          headers: {'content-type': 'application/json'},
        ),
      ),
    );
    addTearDown(client.dispose);

    final incidents = await SupabaseIncidentsRepository(client)
        .fetchIncidentsForVenue('venue-1');

    expect(incidents.map((i) => i.id), ['incident-0', 'incident-3']);
  });
}
