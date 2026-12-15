import 'dart:convert';

import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:supabase_flutter/supabase_flutter.dart';
import 'package:venuewrangler_mobile/features/staff_requests/data/staff_requests_repository.dart';

void main() {
  test('fetchRequestsForVenue reads past the first page in a stable order',
      () async {
    final requests = <http.Request>[];
    final client = SupabaseClient(
      'https://requests.test',
      'public-test-key',
      httpClient: MockClient((r) async {
        requests.add(r);
        final offset = int.parse(r.url.queryParameters['offset']!);
        return http.Response(
          jsonEncode([
            for (var i = offset; i < (offset == 0 ? 500 : 503); i++)
              {
                'id': 'request-$i',
                'venue_id': 'venue-1',
                'organization_id': 'org-1',
                'user_id': 'user-1',
                'kind': 'time_off',
                'status': 'pending',
                'title': 'Request $i',
                'created_at': '2026-10-17T12:00:00Z',
                'updated_at': '2026-10-17T12:00:00Z',
              },
          ]),
          200,
          request: r,
          headers: {'content-type': 'application/json'},
        );
      }),
    );
    addTearDown(client.dispose);

    final result = await SupabaseStaffRequestsRepository(client)
        .fetchRequestsForVenue('venue-1');

    expect(result, hasLength(503));
    expect(result.last.id, 'request-502');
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
}
