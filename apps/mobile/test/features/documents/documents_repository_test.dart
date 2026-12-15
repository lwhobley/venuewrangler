import 'dart:convert';

import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:supabase_flutter/supabase_flutter.dart';
import 'package:venuewrangler_mobile/features/documents/data/documents_repository.dart';

void main() {
  test('getDocuments reads past the first page in a stable order', () async {
    final requests = <http.Request>[];
    final client = SupabaseClient(
      'https://documents.test',
      'public-test-key',
      httpClient: MockClient((r) async {
        requests.add(r);
        final offset = int.parse(r.url.queryParameters['offset']!);
        return http.Response(
          jsonEncode([
            for (var i = offset; i < (offset == 0 ? 500 : 503); i++)
              {
                'id': 'doc-$i',
                'title': 'Document $i',
                'file_name': 'doc-$i.pdf',
                'category': 'sop',
                'mime_type': 'application/pdf',
                'size_bytes': 1024,
                'storage_path': 'org-1/venue-1/doc-$i.pdf',
                'created_at': '2026-10-17T12:00:00Z',
              },
          ]),
          200,
          request: r,
          headers: {'content-type': 'application/json'},
        );
      }),
    );
    addTearDown(client.dispose);

    final documents = await SupabaseDocumentsRepository(client).getDocuments(
      venueId: 'venue-1',
    );

    expect(documents, hasLength(503));
    expect(documents.last.id, 'doc-502');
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
