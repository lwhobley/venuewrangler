import 'dart:convert';

import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:supabase_flutter/supabase_flutter.dart';
import 'package:venuewrangler_mobile/features/tasks/data/tasks_repository.dart';

Map<String, dynamic> _row(int i) => {
      'id': 'task-$i',
      'venue_id': 'venue-1',
      'organization_id': 'org-1',
      'title': 'Task $i',
      'status': 'open',
      'created_at': '2026-01-01T00:00:00Z',
      'updated_at': '2026-01-01T00:00:00Z',
    };

void main() {
  test('reads every task past the API row cap, page by page in a stable order',
      () async {
    const total = 1201;
    final requests = <http.Request>[];
    final client = SupabaseClient(
      'https://tasks.test',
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

    final tasks =
        await SupabaseTasksRepository(client).fetchTasksForVenue('venue-1');

    expect(tasks, hasLength(total));
    expect(tasks.last.id, 'task-${total - 1}');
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
}
