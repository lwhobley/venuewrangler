import 'dart:convert';

import 'package:supabase_flutter/supabase_flutter.dart';

/// True when [session]'s access-token AMR includes a `recovery` method.
///
/// Used at bootstrap so a password-recovery session still forces `/reset-password`
/// even if the durable latch key was never persisted (crash before write).
bool sessionLooksLikePasswordRecovery(Session? session) {
  if (session == null) return false;
  final payload = decodeJwtPayload(session.accessToken);
  if (payload == null) return false;
  final amr = payload['amr'];
  if (amr is! List) return false;
  for (final entry in amr) {
    if (entry is Map && entry['method'] == 'recovery') return true;
    if (entry is String && entry == 'recovery') return true;
  }
  return false;
}

/// Identifies the password recovery that produced [session]: the user id plus the `recovery`
/// AMR entry's timestamp, e.g. `u1:1700000000`. GoTrue keeps that AMR entry on every token
/// refreshed from a recovery sign-in, so after the password is reset this marker lets bootstrap
/// tell "this recovery is finished" apart from a newer reset link (which has a new timestamp).
/// Null when the session is not a recovery session or the entry carries no timestamp.
String? passwordRecoveryMarker(Session? session) {
  if (session == null) return null;
  final payload = decodeJwtPayload(session.accessToken);
  final amr = payload?['amr'];
  if (amr is! List) return null;
  for (final entry in amr) {
    if (entry is Map && entry['method'] == 'recovery') {
      final timestamp = entry['timestamp'];
      if (timestamp is num) return '${session.user.id}:${timestamp.toInt()}';
    }
  }
  return null;
}

/// Decodes the middle segment of a JWT without verifying the signature.
/// Returns null when the token is malformed.
Map<String, dynamic>? decodeJwtPayload(String token) {
  final parts = token.split('.');
  if (parts.length < 2) return null;
  try {
    final normalized = base64Url.normalize(parts[1]);
    final json = utf8.decode(base64Url.decode(normalized));
    final decoded = jsonDecode(json);
    return decoded is Map<String, dynamic>
        ? decoded
        : decoded is Map
            ? Map<String, dynamic>.from(decoded)
            : null;
  } catch (_) {
    return null;
  }
}

/// When [session] itself was authenticated: the latest `amr` timestamp in its access token
/// (password, otp/magic link, totp...). Unlike `user.lastSignInAt`, which is the account's most
/// recent sign-in on any device, this belongs to this session and survives token refreshes.
/// Null when the token carries no usable `amr` timestamp.
DateTime? sessionAuthenticatedAt(Session? session) {
  if (session == null) return null;
  final amr = decodeJwtPayload(session.accessToken)?['amr'];
  if (amr is! List) return null;
  int? latest;
  for (final entry in amr) {
    if (entry is Map) {
      final timestamp = entry['timestamp'];
      if (timestamp is num && (latest == null || timestamp.toInt() > latest)) {
        latest = timestamp.toInt();
      }
    }
  }
  return latest == null
      ? null
      : DateTime.fromMillisecondsSinceEpoch(latest * 1000, isUtc: true);
}
