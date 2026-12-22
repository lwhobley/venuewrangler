import 'dart:async';
import 'dart:convert';
import 'dart:io';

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

  test('the newest messages come oldest first, in parts the API can return',
      () async {
    final ranges = <(int, int)>[];
    final client = SupabaseClient(
      'https://chat.test',
      'public-test-key',
      httpClient: MockClient((r) async {
        final params = r.url.queryParameters;
        final offset = int.parse(params['offset']!);
        final limit = int.parse(params['limit']!);
        ranges.add((offset, limit));
        expect(params['order'], contains(',id.'));
        // 1,300 messages, newest first.
        return http.Response(
          jsonEncode([
            for (var i = offset; i < offset + limit && i < 1300; i++)
              {
                'id': 'msg-${1299 - i}',
                'organization_id': 'org-1',
                'venue_id': 'venue-1',
                'conversation_id': 'conv-1',
                'text': 'hi',
                'created_at': '2026-10-07T12:00:00Z',
                'updated_at': '2026-10-07T12:00:00Z',
              },
          ]),
          200,
          request: r,
          headers: {'content-type': 'application/json'},
        );
      }),
    );
    addTearDown(client.dispose);
    final repo = SupabaseChatRepository(client);

    final latest = await repo.getMessages(conversationId: 'conv-1', limit: 51);
    expect(latest, hasLength(51));
    expect(latest.first.id, 'msg-1249');
    expect(latest.last.id, 'msg-1299');
    expect(ranges, [(0, 51)]);

    ranges.clear();
    final many = await repo.getMessages(conversationId: 'conv-1', limit: 1201);
    expect(many, hasLength(1201));
    expect(many.first.id, 'msg-99');
    expect(ranges, [(0, 500), (500, 500), (1000, 201)]);
  });

  test('watchMessages emits each time the live channel connects', () async {
    // A real socket server, so the library's own reconnect is what is tested. The test
    // binding blocks HTTP clients by default.
    final overrides = HttpOverrides.current;
    HttpOverrides.global = null;
    addTearDown(() => HttpOverrides.global = overrides);
    final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    addTearDown(() => server.close(force: true));
    final sockets = <WebSocket>[];
    server.listen((request) async {
      final socket = await WebSocketTransformer.upgrade(request);
      sockets.add(socket);
      socket.listen((frame) {
        final [joinRef, ref, topic, event, payload] =
            jsonDecode(frame as String) as List<dynamic>;
        Object? response = <String, Object?>{};
        if (event == 'phx_join') {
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
    final client = SupabaseClient(
      'http://127.0.0.1:${server.port}',
      'public-test-key',
    );
    addTearDown(client.dispose);

    var emitted = 0;
    final events = StreamController<void>.broadcast();
    addTearDown(events.close);
    final sub =
        SupabaseChatRepository(client).watchMessages('conv-1').listen((_) {
      emitted++;
      events.add(null);
    });
    addTearDown(sub.cancel);
    await events.stream.first.timeout(const Duration(seconds: 10));
    expect(emitted, 1);

    // The connection drops, as it does when the app goes to the background.
    final reconnected = events.stream.first;
    await sockets.single.close();
    await reconnected.timeout(const Duration(seconds: 20));
    expect(emitted, 2);
  });

  group('sendMessage', () {
    String jwt(Map<String, Object?> claims) {
      String part(Object value) =>
          base64Url.encode(utf8.encode(jsonEncode(value))).replaceAll('=', '');
      return '${part({'alg': 'HS256', 'typ': 'JWT'})}.${part(claims)}.sig';
    }

    /// A client signed in as user-1. The conversation lookup always succeeds; an insert is
    /// refused as a duplicate when [saved] is set, and a read of the message returns [saved].
    Future<SupabaseClient> signedIn(
      List<http.Request> requests, {
      Map<String, dynamic>? saved,
    }) async {
      http.Response json(http.Request r, Object? body, [int status = 200]) =>
          http.Response(
            jsonEncode(body),
            status,
            request: r,
            headers: {'content-type': 'application/json'},
          );
      final client = SupabaseClient(
        'https://chat.test',
        'public-test-key',
        httpClient: MockClient((r) async {
          requests.add(r);
          if (r.url.path.endsWith('/conversations')) {
            return json(r, {'venue_id': 'venue-1', 'organization_id': 'org-1'});
          }
          if (r.method == 'GET') return json(r, [if (saved != null) saved]);
          if (saved != null) {
            return json(
              r,
              {
                'code': '23505',
                'message': 'duplicate key value violates unique constraint',
                'details': null,
                'hint': null,
              },
              409,
            );
          }
          return json(
            r,
            {
              ...jsonDecode(r.body) as Map<String, dynamic>,
              'created_at': '2026-10-07T12:00:00Z',
              'updated_at': '2026-10-07T12:00:00Z',
            },
            201,
          );
        }),
      );
      addTearDown(client.dispose);
      final expiresAt = DateTime.now().millisecondsSinceEpoch ~/ 1000 + 3600;
      await client.auth.recoverSession(
        jsonEncode({
          'access_token': jwt({'sub': 'user-1', 'exp': expiresAt}),
          'refresh_token': 'refresh',
          'token_type': 'bearer',
          'expires_in': 3600,
          'expires_at': expiresAt,
          'user': {
            'id': 'user-1',
            'aud': 'authenticated',
            'app_metadata': <String, Object?>{},
            'user_metadata': <String, Object?>{},
            'created_at': '2026-01-01T00:00:00Z',
          },
        }),
      );
      return client;
    }

    Map<String, dynamic> savedMessage({String conversationId = 'conv-1'}) => {
          'id': 'request-1',
          'organization_id': 'org-1',
          'venue_id': 'venue-1',
          'conversation_id': conversationId,
          'sender_id': 'user-1',
          'text': 'On my way',
          'created_at': '2026-10-07T12:00:00Z',
          'updated_at': '2026-10-07T12:00:00Z',
        };

    test('a message is inserted under the caller\'s request ID', () async {
      final requests = <http.Request>[];
      final client = await signedIn(requests);

      final message = await SupabaseChatRepository(client).sendMessage(
        requestId: 'request-1',
        conversationId: 'conv-1',
        text: 'On my way',
      );

      final insert = requests.singleWhere((r) => r.method == 'POST');
      expect(insert.url.path, '/rest/v1/messages');
      expect(jsonDecode(insert.body), containsPair('id', 'request-1'));
      expect(message.id, 'request-1');
    });

    test('sending again under the same request ID does not post it twice',
        () async {
      final requests = <http.Request>[];
      final client = await signedIn(requests, saved: savedMessage());

      final message = await SupabaseChatRepository(client).sendMessage(
        requestId: 'request-1',
        conversationId: 'conv-1',
        text: 'On my way',
      );

      // The duplicate is the message already saved in this conversation: success.
      expect(message.id, 'request-1');
      expect(message.conversationId, 'conv-1');
      expect(requests.last.url.queryParameters['id'], 'eq.request-1');
    });

    test('an ID already used in another conversation is not taken as sent',
        () async {
      final client =
          await signedIn([], saved: savedMessage(conversationId: 'conv-2'));

      await expectLater(
        SupabaseChatRepository(client).sendMessage(
          requestId: 'request-1',
          conversationId: 'conv-1',
          text: 'On my way',
        ),
        throwsA(isA<PostgrestException>()),
      );
    });
  });
}
