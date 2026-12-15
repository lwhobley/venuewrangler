import 'dart:convert';

import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:supabase_flutter/supabase_flutter.dart';
import 'package:venuewrangler_mobile/core/auth/auth_repository.dart';

String _jwt(Map<String, Object?> claims) {
  String part(Object value) =>
      base64Url.encode(utf8.encode(jsonEncode(value))).replaceAll('=', '');
  return '${part({'alg': 'HS256', 'typ': 'JWT'})}.${part(claims)}.sig';
}

Map<String, Object?> _user({required bool mustChangePassword}) => {
      'id': 'u1',
      'aud': 'authenticated',
      'app_metadata': {
        if (mustChangePassword) 'must_change_password': true,
      },
      'user_metadata': <String, Object?>{},
      'created_at': '2026-01-01T00:00:00Z',
    };

Map<String, Object?> _session({required bool mustChangePassword}) {
  final expiresAt = DateTime.now().millisecondsSinceEpoch ~/ 1000 + 3600;
  return {
    'access_token': _jwt({'aal': 'aal1', 'sub': 'u1', 'exp': expiresAt}),
    'refresh_token': 'refresh',
    'token_type': 'bearer',
    'expires_in': 3600,
    'expires_at': expiresAt,
    'user': _user(mustChangePassword: mustChangePassword),
  };
}

/// A client signed in as an admin-created account still on its starting password. `PUT /user`
/// answers like Supabase Auth does: with the user as it was before the write, flag included.
Future<SupabaseClient> _client({
  required List<String> requests,
  required http.Response Function(http.Request request) onRefresh,
}) async {
  final client = SupabaseClient(
    'https://auth.test',
    'public-test-key',
    httpClient: MockClient((request) async {
      requests.add('${request.method} ${request.url.path}');
      if (request.url.path.endsWith('/token')) return onRefresh(request);
      return http.Response(
        jsonEncode(_user(mustChangePassword: true)),
        200,
        request: request,
        headers: {'content-type': 'application/json'},
      );
    }),
  );
  addTearDown(client.dispose);
  await client.auth
      .recoverSession(jsonEncode(_session(mustChangePassword: true)));
  return client;
}

void main() {
  test(
      'updatePassword refreshes the session so the cleared must_change_password '
      'flag is loaded', () async {
    final requests = <String>[];
    final client = await _client(
      requests: requests,
      // The trigger cleared the flag, and a refreshed session reads the stored user.
      onRefresh: (request) => http.Response(
        jsonEncode(_session(mustChangePassword: false)),
        200,
        request: request,
        headers: {'content-type': 'application/json'},
      ),
    );

    await SupabaseAuthRepository(client).updatePassword('Stronger123!');

    expect(requests, ['PUT /auth/v1/user', 'POST /auth/v1/token']);
    expect(
      client.auth.currentSession?.user.appMetadata['must_change_password'],
      isNull,
    );
  });

  test('updatePassword still succeeds when that refresh fails', () async {
    final requests = <String>[];
    final client = await _client(
      requests: requests,
      // A 4xx fails at once; a 5xx or a dropped connection is retried for seconds first.
      onRefresh: (request) => http.Response(
        jsonEncode({'code': 400, 'msg': 'Invalid Refresh Token'}),
        400,
        request: request,
        headers: {'content-type': 'application/json'},
      ),
    );

    await SupabaseAuthRepository(client).updatePassword('Stronger123!');

    expect(requests, ['PUT /auth/v1/user', 'POST /auth/v1/token']);
  });
}
