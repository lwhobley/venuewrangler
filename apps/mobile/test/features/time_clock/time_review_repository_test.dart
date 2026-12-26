import 'dart:convert';

import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:supabase_flutter/supabase_flutter.dart';
import 'package:venuewrangler_mobile/features/time_clock/data/time_review_repository.dart';

void main() {
  test('names and kept hours are read past the 1,000 rows one answer holds',
      () async {
    const total = 1001;
    final orders = <String>{};
    final client = SupabaseClient(
      'https://payroll.test',
      'public-test-key',
      httpClient: MockClient((r) async {
        final query = r.url.queryParameters;
        orders.add('${r.url.pathSegments.last} ${query['order']}');
        final from = int.parse(query['offset'] ?? '0');
        final asked = int.parse(query['limit'] ?? '$total');
        final to = [from + asked, from + 1000, total].reduce(
          (a, b) => a < b ? a : b,
        );
        return http.Response(
          jsonEncode([
            for (var i = from; i < to; i++)
              r.url.path.endsWith('time_review_people')
                  ? {'user_id': 'user-$i', 'display_name': 'Name $i'}
                  : {
                      'id': 'kept-$i',
                      'person': 'person-$i',
                      'display_name': null,
                      'clock_in_at': '2026-12-01T08:00:00Z',
                      'clock_out_at': '2026-12-01T16:00:00Z',
                      'breaks': <Object>[],
                    },
          ]),
          200,
          request: r,
          headers: {'content-type': 'application/json'},
        );
      }),
    );
    addTearDown(client.dispose);
    final repository = TimeReviewRepository(client);
    final from = DateTime.utc(2026, 12);
    final to = DateTime.utc(2027);

    final people = await repository.people('venue', from, to);
    final kept = await repository.retained('venue', from, to);

    expect(people, hasLength(total));
    expect(kept.map((r) => r.entry.id).toSet(), hasLength(total));
    // Without a unique last column, rows could repeat or go missing between pages.
    expect(orders, {
      'time_review_people user_id.asc.nullslast',
      'retained_time_review clock_in_at.asc.nullslast,id.asc.nullslast',
    });
  });
}
