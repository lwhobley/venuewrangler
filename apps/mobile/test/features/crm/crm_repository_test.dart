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

  group('creates carry the caller\'s request ID as the row ID', () {
    /// Answers every insert with the row sent plus the columns the database fills in.
    SupabaseClient client(List<http.Request> requests) {
      final client = SupabaseClient(
        'https://crm.test',
        'public-test-key',
        httpClient: MockClient((r) async {
          requests.add(r);
          return http.Response(
            jsonEncode({
              ...jsonDecode(r.body) as Map<String, dynamic>,
              'status': 'new',
              'created_at': '2026-10-07T12:00:00Z',
              'updated_at': '2026-10-07T12:00:00Z',
            }),
            201,
            request: r,
            headers: {'content-type': 'application/json'},
          );
        }),
      );
      addTearDown(client.dispose);
      return client;
    }

    test('a lead', () async {
      final requests = <http.Request>[];

      final lead = await SupabaseCrmRepository(client(requests)).createLead(
        requestId: 'request-1',
        venueId: 'venue-1',
        fullName: 'Pat Client',
      );

      expect(requests.single.url.path, '/rest/v1/crm_leads');
      expect(jsonDecode(requests.single.body), {
        'id': 'request-1',
        'venue_id': 'venue-1',
        'full_name': 'Pat Client',
      });
      expect(lead.id, 'request-1');
    });

    test('a lead note', () async {
      final requests = <http.Request>[];

      await SupabaseCrmRepository(client(requests)).addNote(
        requestId: 'request-1',
        venueId: 'venue-1',
        leadId: 'lead-1',
        text: 'Called back',
      );

      expect(requests.single.url.path, '/rest/v1/crm_notes');
      expect(jsonDecode(requests.single.body), {
        'id': 'request-1',
        'venue_id': 'venue-1',
        'lead_id': 'lead-1',
        'text': 'Called back',
      });
    });

    test('a BEO', () async {
      final requests = <http.Request>[];

      final beo = await SupabaseCrmRepository(client(requests)).createBeo(
        requestId: 'request-1',
        venueId: 'venue-1',
        eventName: 'Founders Dinner',
        guestCount: 40,
      );

      expect(requests.single.url.path, '/rest/v1/crm_beos');
      expect(jsonDecode(requests.single.body), {
        'id': 'request-1',
        'venue_id': 'venue-1',
        'event_name': 'Founders Dinner',
        'guest_count': 40,
      });
      expect(beo.id, 'request-1');
    });
  });
}
