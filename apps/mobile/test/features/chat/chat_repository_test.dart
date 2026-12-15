import 'dart:convert';

import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:supabase_flutter/supabase_flutter.dart';
import 'package:venuewrangler_mobile/features/chat/data/chat_repository.dart';

void main() {
  test('conversations past the first page are loaded too', () async {
    Map<String, dynamic> row(int i) => {
          'id': 'conv-$i',
          'organization_id': 'org-1',
          'venue_id': 'venue-1',
          'created_at': '2026-10-07T12:00:00Z',
          'updated_at': '2026-10-07T12:00:00Z',
        };
    final requests = <http.Request>[];
    final client = SupabaseClient(
      'https://chat.test',
      'public-test-key',
      httpClient: MockClient((r) async {
        requests.add(r);
        final offset = int.parse(r.url.queryParameters['offset'] ?? '0');
        final limit = int.parse(r.url.queryParameters['limit']!);
        // 1,203 conversations: more than the API returns for an unranged select.
        final end = offset + limit > 1203 ? 1203 : offset + limit;
        return http.Response(
          jsonEncode([for (var i = offset; i < end; i++) row(i)]),
          200,
          request: r,
          headers: {'content-type': 'application/json'},
        );
      }),
    );
    addTearDown(client.dispose);

    final conversations = await SupabaseChatRepository(client)
        .getConversations(venueId: 'venue-1');

    expect(conversations, hasLength(1203));
    expect(conversations.last.id, 'conv-1202');
    expect(requests, hasLength(3));
    // A unique tie-breaker keeps the pages stable.
    expect(requests.first.url.queryParameters['order'], contains(',id.'));
  });
}
