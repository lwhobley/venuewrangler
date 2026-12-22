import 'dart:convert';

import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:supabase_flutter/supabase_flutter.dart';
import 'package:venuewrangler_mobile/features/crm/data/crm_repository.dart';
import 'package:venuewrangler_mobile/features/crm/domain/crm_beo.dart';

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

  group('lists read past the first page in a stable order', () {
    SupabaseClient client(Map<String, dynamic> Function(int i) row) {
      final client = SupabaseClient(
        'https://crm.test',
        'public-test-key',
        httpClient: MockClient((r) async {
          final params = r.url.queryParameters;
          expect(params['order'], contains(',id.'));
          final offset = int.parse(params['offset']!);
          final limit = int.parse(params['limit']!);
          return http.Response(
            jsonEncode([
              for (var i = offset; i < offset + limit && i < 1203; i++)
                {
                  'id': 'row-$i',
                  'venue_id': 'venue-1',
                  'created_at': '2026-10-07T12:00:00Z',
                  'updated_at': '2026-10-07T12:00:00Z',
                  ...row(i),
                },
            ]),
            200,
            request: r,
            headers: {'content-type': 'application/json'},
          );
        }),
      );
      addTearDown(client.dispose);
      return client;
    }

    test('leads', () async {
      final leads = await SupabaseCrmRepository(
        client((i) => {'full_name': 'Lead $i', 'status': 'new'}),
      ).getLeads(venueId: 'venue-1');
      expect(leads, hasLength(1203));
      expect(leads.last.id, 'row-1202');
    });

    test('BEOs', () async {
      final beos = await SupabaseCrmRepository(
        client((i) => {'event_name': 'Event $i', 'status': 'draft'}),
      ).getBeos(venueId: 'venue-1');
      expect(beos, hasLength(1203));
      expect(beos.last.id, 'row-1202');
    });

    test('contracts', () async {
      final contracts = await SupabaseCrmRepository(
        client((i) => {'contract_number': 'CT-$i', 'status': 'sent'}),
      ).getContracts(venueId: 'venue-1');
      expect(contracts, hasLength(1203));
      expect(contracts.last.id, 'row-1202');
    });
  });

  group('updateBeo', () {
    CrmBeo beo({DateTime? eventDate, String? space, String? notes}) => CrmBeo(
          id: 'beo-1',
          venueId: 'venue-1',
          eventName: 'Founders Dinner',
          eventDate: eventDate,
          venueSpace: space,
          internalNotes: notes,
          status: 'draft',
          createdAt: DateTime.utc(2026, 10, 7),
          updatedAt: DateTime.utc(2026, 10, 7),
        );

    SupabaseCrmRepository repository(
      List<http.Request> requests, {
      bool applied = true,
    }) {
      final client = SupabaseClient(
        'https://crm.test',
        'public-test-key',
        httpClient: MockClient((r) async {
          requests.add(r);
          // An update asks for a single object; none is a 406, not an empty list.
          final refused = r.method == 'PATCH' && !applied;
          return http.Response(
            jsonEncode(
              refused
                  ? {
                      'code': 'PGRST116',
                      'message': 'JSON object requested, multiple (or no) '
                          'rows returned',
                      'details': 'Results contain 0 rows, '
                          'application/vnd.pgrst.object+json requires 1 row',
                      'hint': null,
                    }
                  : r.method == 'PATCH'
                      ? {'id': 'beo-1'}
                      : [
                          {'id': 'beo-1'},
                        ],
            ),
            refused ? 406 : 200,
            request: r,
            headers: {'content-type': 'application/json'},
          );
        }),
      );
      addTearDown(client.dispose);
      return SupabaseCrmRepository(client);
    }

    test('sends only the details that changed, including cleared ones',
        () async {
      final requests = <http.Request>[];
      await repository(requests).updateBeo(
        original: beo(space: 'Loft', notes: 'Load-in at 16:00'),
        edited: beo(
          eventDate: DateTime.utc(2027, 1, 5, 19),
          notes: 'Load-in at 16:00',
        ),
      );
      final request = requests.single;
      expect(request.method, 'PATCH');
      expect(request.url.queryParameters['id'], 'eq.beo-1');
      expect(jsonDecode(request.body), {
        'event_date': '2027-01-05T19:00:00.000Z',
        'venue_space': null,
      });
    });

    test('nothing changed is no request', () async {
      final requests = <http.Request>[];
      await repository(requests)
          .updateBeo(original: beo(space: 'Loft'), edited: beo(space: 'Loft'));
      expect(requests, isEmpty);
    });

    test('an update the server did not apply is an error', () async {
      await expectLater(
        repository([], applied: false)
            .updateBeo(original: beo(), edited: beo(space: 'Loft')),
        throwsA(
          isA<PostgrestException>().having((e) => e.code, 'code', '42501'),
        ),
      );
    });
  });
}
