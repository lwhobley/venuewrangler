import 'dart:convert';

import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:supabase_flutter/supabase_flutter.dart';
import 'package:venuewrangler_mobile/features/crm/data/crm_repository.dart';

void main() {
  test('a BEO charge is inserted under the caller\'s request ID', () async {
    final requests = <http.Request>[];
    final client = SupabaseClient(
      'https://crm.test',
      'public-test-key',
      httpClient: MockClient((r) async {
        requests.add(r);
        return http.Response(
          r.body,
          201,
          request: r,
          headers: {'content-type': 'application/json'},
        );
      }),
    );
    addTearDown(client.dispose);

    await SupabaseCrmRepository(client).addBeoCharge(
      requestId: 'request-1',
      beoId: 'beo-1',
      venueId: 'venue-1',
      description: 'Linen rental',
      category: 'rental',
      amountCents: 4550,
    );

    final request = requests.single;
    expect(request.url.path, '/rest/v1/crm_beo_charges');
    // The row ID is the request ID, so a retry of the same request hits the primary key
    // instead of inserting a second charge.
    expect(jsonDecode(request.body), containsPair('id', 'request-1'));
    expect(jsonDecode(request.body), containsPair('amount_cents', 4550));
  });
}
