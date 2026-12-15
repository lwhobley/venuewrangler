import 'dart:convert';

import 'package:flutter_test/flutter_test.dart';
import 'package:supabase_flutter/supabase_flutter.dart';
import 'package:venuewrangler_mobile/core/auth/recovery_session.dart';
import 'package:venuewrangler_mobile/features/auth/pin_settings_screen.dart';

Session _session(Object? amr) {
  String part(Map<String, Object?> json) =>
      base64Url.encode(utf8.encode(jsonEncode(json))).replaceAll('=', '');
  final token =
      '${part({'alg': 'HS256'})}.${part({'sub': 'u1', 'amr': amr})}.sig';
  return Session(
    accessToken: token,
    tokenType: 'bearer',
    user: const User(
      id: 'u1',
      appMetadata: {},
      userMetadata: {},
      aud: 'authenticated',
      createdAt: '2026-01-01T00:00:00Z',
    ),
  );
}

void main() {
  final now = DateTime.utc(2026, 12, 16, 12);

  test('a sign-in within the window counts as a fresh step-up', () {
    expect(signedInRecently(DateTime.utc(2026, 12, 16, 11, 55), now), isTrue);
    expect(signedInRecently(DateTime.utc(2026, 12, 16, 11, 50), now), isTrue);
  });

  test('an older, missing or future sign-in does not', () {
    expect(
      signedInRecently(DateTime.utc(2026, 12, 16, 11, 49, 59), now),
      isFalse,
    );
    expect(signedInRecently(null, now), isFalse);
    expect(signedInRecently(DateTime.utc(2026, 12, 16, 12, 5), now), isFalse);
  });

  test('sessionAuthenticatedAt reads this session\'s latest amr timestamp', () {
    final at = sessionAuthenticatedAt(
      _session([
        {'method': 'password', 'timestamp': 1797000000},
        {'method': 'totp', 'timestamp': 1797000300},
      ]),
    );
    expect(at, DateTime.fromMillisecondsSinceEpoch(1797000300000, isUtc: true));
  });

  test('sessionAuthenticatedAt is null without a usable amr', () {
    expect(sessionAuthenticatedAt(null), isNull);
    expect(sessionAuthenticatedAt(_session(null)), isNull);
    expect(sessionAuthenticatedAt(_session(['password'])), isNull);
  });
}
