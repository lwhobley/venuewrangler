import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:supabase_flutter/supabase_flutter.dart';
import 'package:venuewrangler_mobile/core/network/supabase_providers.dart';
import 'package:venuewrangler_mobile/features/schedules/application/schedules_providers.dart';
import 'package:venuewrangler_mobile/features/schedules/data/schedules_repository.dart';

/// A Supabase client whose REST calls are answered by [respond] and recorded in [requests].
SupabaseClient _supabase(
  List<http.Request> requests,
  http.Response Function(http.Request r) respond,
) {
  final client = SupabaseClient(
    'https://schedules.test',
    'public-test-key',
    httpClient: MockClient((r) async {
      requests.add(r);
      return respond(r);
    }),
  );
  addTearDown(client.dispose);
  return client;
}

http.Response _json(http.Request r, Object? body) => http.Response(
      jsonEncode(body),
      200,
      request: r,
      headers: {'content-type': 'application/json'},
    );

void main() {
  test('updateShift: an emptied role is stored as null, like the section',
      () async {
    final requests = <http.Request>[];
    final repo = SupabaseSchedulesRepository(
      _supabase(
        requests,
        (r) => _json(r, [
          {'id': 'shift-1'},
        ]),
      ),
    );

    await repo.updateShift(shiftId: 'shift-1', roleLabel: '', section: '');

    expect(requests.single.method, 'PATCH');
    expect(
      jsonDecode(requests.single.body),
      {'role_label': null, 'section': null},
    );
  });

  test('taking a shift applies only while nobody has offered to', () async {
    final requests = <http.Request>[];
    final repo = SupabaseSchedulesRepository(
      // The write matches nothing; the check for the row finds it.
      _supabase(
        requests,
        (r) => _json(
          r,
          r.method == 'PATCH'
              ? []
              : [
                  {'id': 'swap-1'},
                ],
        ),
      ),
    );
    await expectLater(
      repo.acceptSwap(swapId: 'swap-1', accepterUserId: 'me'),
      throwsA(
        isA<PostgrestException>().having((e) => e.code, 'code', '42501'),
      ),
    );
    expect(requests.first.url.queryParameters['status'], 'eq.pending');
  });

  test('a claim by someone whose account is gone can be rejected', () async {
    final requests = <http.Request>[];
    final repo = SupabaseSchedulesRepository(
      _supabase(
        requests,
        (r) => _json(r, [
          {'id': 'swap-1'},
        ]),
      ),
    );
    await repo.reopenSwap('swap-1', claimedBy: null);
    expect(requests.single.url.queryParameters['accepted_by'], 'is.null');
  });

  test('shifts are read in the order they happen', () async {
    final requests = <http.Request>[];
    final repo = SupabaseSchedulesRepository(
      _supabase(requests, (r) => _json(r, [])),
    );
    await repo.fetchShiftsForVenue('venue-1');
    expect(
      requests.single.url.queryParameters['order'],
      startsWith('start_time.asc'),
    );
  });

  test('fetchSwapsForVenue reads past the first page in a stable order',
      () async {
    final requests = <http.Request>[];
    final repo = SupabaseSchedulesRepository(
      _supabase(requests, (r) {
        final offset = int.parse(r.url.queryParameters['offset']!);
        return _json(r, [
          for (var i = offset; i < (offset == 0 ? 500 : 503); i++)
            {
              'id': 'swap-$i',
              'venue_id': 'venue-1',
              'shift_id': 'shift-$i',
              'requested_by': 'user-1',
              'status': 'cancelled',
            },
        ]);
      }),
    );

    final swaps = await repo.fetchSwapsForVenue('venue-1');

    expect(swaps, hasLength(503));
    expect(swaps.last.id, 'swap-502');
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

  test('a shift with a status this app does not know is left out of the list',
      () async {
    Map<String, dynamic> row(String id, String status) => {
          'id': id,
          'venue_id': 'venue-1',
          'start_time': '2026-10-05T18:00:00Z',
          'end_time': '2026-10-05T22:00:00Z',
          'status': status,
        };
    final repo = SupabaseSchedulesRepository(
      _supabase(
        [],
        (r) => _json(r, [
          row('shift-1', 'scheduled'),
          row('shift-2', 'on_hold'),
          row('shift-3', 'cancelled'),
        ]),
      ),
    );

    final shifts = await repo.fetchShiftsForVenue('venue-1');

    expect(shifts.map((s) => s.id), ['shift-1', 'shift-3']);
  });

  test('a swap with a status this app does not know is left out of the list',
      () async {
    Map<String, dynamic> row(String id, String status) => {
          'id': id,
          'venue_id': 'venue-1',
          'shift_id': 'shift-1',
          'requested_by': 'user-1',
          'status': status,
        };
    final repo = SupabaseSchedulesRepository(
      _supabase(
        [],
        (r) => _json(r, [
          row('swap-1', 'pending'),
          row('swap-2', 'escalated'),
          row('swap-3', 'claimed'),
        ]),
      ),
    );

    final swaps = await repo.fetchSwapsForVenue('venue-1');

    expect(swaps.map((s) => s.id), ['swap-1', 'swap-3']);
  });

  test('a shift is inserted under the caller\'s request ID', () async {
    final requests = <http.Request>[];
    final repo = SupabaseSchedulesRepository(
      _supabase(requests, (r) => _json(r, jsonDecode(r.body))),
    );

    await repo.createShift(
      requestId: 'request-1',
      venueId: 'venue-1',
      startTime: DateTime.utc(2026, 10, 5, 18),
      endTime: DateTime.utc(2026, 10, 5, 22),
    );

    expect(requests.single.url.path, '/rest/v1/shifts');
    expect(jsonDecode(requests.single.body), containsPair('id', 'request-1'));
  });

  test('shifts are fetched again each time the live channel connects',
      () async {
    // A real socket server, so the library's own reconnect is what is tested. The test
    // binding blocks HTTP clients by default.
    final overrides = HttpOverrides.current;
    HttpOverrides.global = null;
    addTearDown(() => HttpOverrides.global = overrides);
    final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    addTearDown(() => server.close(force: true));
    final sockets = <WebSocket>[];
    final firstRead = Completer<void>();
    var inserted = false;
    server.listen((request) async {
      final socket = await WebSocketTransformer.upgrade(request);
      sockets.add(socket);
      socket.listen((frame) async {
        final [joinRef, ref, topic, event, payload] =
            jsonDecode(frame as String) as List<dynamic>;
        Object? response = <String, Object?>{};
        if (event == 'phx_join') {
          // A shift added after the REST snapshot, before the channel is live.
          await firstRead.future;
          inserted = true;
          final changes =
              ((payload as Map)['config'] as Map)['postgres_changes'];
          response = {
            'postgres_changes': [
              for (final (i, change) in (changes as List).indexed)
                {...change as Map, 'id': i + 1},
            ],
          };
        }
        socket.add(
          jsonEncode([
            joinRef,
            ref,
            topic,
            'phx_reply',
            {'status': 'ok', 'response': response},
          ]),
        );
      });
    });
    var fetches = 0;
    final events = StreamController<void>.broadcast();
    addTearDown(events.close);
    final client = SupabaseClient(
      'http://127.0.0.1:${server.port}',
      'public-test-key',
      httpClient: MockClient((r) async {
        fetches++;
        events.add(null);
        if (!firstRead.isCompleted) firstRead.complete();
        return _json(r, [
          if (inserted)
            {
              'id': 'added-before-join',
              'venue_id': 'venue-1',
              'start_time': '2026-10-05T18:00:00Z',
              'end_time': '2026-10-05T22:00:00Z',
              'status': 'scheduled',
            },
        ]);
      }),
    );
    addTearDown(client.dispose);
    final container = ProviderContainer(
      overrides: [supabaseClientProvider.overrideWithValue(client)],
    );
    addTearDown(container.dispose);
    Future<void> fetched(int count) async {
      while (fetches < count) {
        await events.stream.first.timeout(const Duration(seconds: 20));
      }
      // Longer than the provider's debounce: a fetch must not cause another one.
      await Future<void>.delayed(const Duration(seconds: 1));
      expect(fetches, count);
    }

    final shifts = shiftsForVenueProvider('venue-1');
    container.listen(shifts, (_, __) {});
    await fetched(2);
    expect(
      (await container.read(shifts.future)).single.id,
      'added-before-join',
    );
    expect(sockets, hasLength(1));

    // The connection drops, as it does when the app goes to the background.
    await sockets.single.close();
    await fetched(3);
  });
}
