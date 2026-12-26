import 'dart:convert';
import 'dart:io';

import 'package:flutter/foundation.dart' show kIsWeb;
import 'package:flutter/services.dart';
import 'package:supabase_flutter/supabase_flutter.dart';
import 'package:uuid/uuid.dart';

import '../storage/secure_session_storage.dart';

/// Client side of iOS App Attest — talks to `supabase/functions/device-attestation` and its
/// real cryptographic verification in `supabase/functions/_shared/app-attest.ts`. Android has a
/// separate, net-new Play Integrity client path not covered here (no prior implementation to
/// port — see `core/security/README.md`); `isSupported()`/`attestDevice()` are both always
/// `false`/no-ops on non-iOS platforms by design, not a gap in this file.
///
/// Two-step flow, matching the server's device-attestation/index.ts exactly:
///   1. Ask the server for a signed, single-use challenge bound to this user + device_id
///      (`action: "challenge"`). The server now also tracks it server-side for single-use
///      enforcement (see the `attestation_challenges` table) — this client doesn't need to know
///      that, it just has to send the same challenge token back unmodified.
///   2. Generate a DeviceCheck key, attest it against that challenge's nonce, and send the
///      attestation object back for verification. Once accepted, the key is kept and later
///      sign-ins by the same person skip all of this.
///
/// This feature runs in `observe` mode only on the server (see device-attestation/index.ts's
/// header comment) — it never blocks or gates anything here either. [attestDevice] never
/// throws; every failure path returns `false` so a caller can fire-and-forget this on a timer
/// or after sign-in without needing its own try/catch.
class AppAttestService {
  AppAttestService({
    required SupabaseClient client,
    SecureSessionStorage storage = const SecureSessionStorage(),
    MethodChannel? channel,
    bool Function()? isIOS,
  })  : _client = client,
        _storage = storage,
        _channel =
            channel ?? const MethodChannel('com.venuewrangler.app/app_attest'),
        _isIOS = isIOS ?? (() => !kIsWeb && Platform.isIOS);

  final SupabaseClient _client;
  final SecureSessionStorage _storage;
  final MethodChannel _channel;
  // Injectable so widget/unit tests can exercise the iOS code path on a non-iOS test host,
  // rather than every non-iOS CI run silently short-circuiting this file's actual logic.
  final bool Function() _isIOS;

  static const _deviceIdStorageKey = 'app_attest.device_id';
  static const _keyIdStorageKey = 'app_attest.key_id';

  /// User id, a space and the key id, once the server has accepted the key. The server keeps keys per
  /// person, and Apple lets a key be attested only once, so another person signing in on this
  /// device needs a key of their own.
  static const _attestedForStorageKey = 'app_attest.attested_for';

  // DCError codes, passed through by AppAttestPlugin.swift.
  static const _invalidKey = 3;
  static const _serverUnavailable = 4;

  String _attestedFor(String keyId) =>
      '${_client.auth.currentUser?.id ?? ''} $keyId';

  Future<bool> _isAttested(String keyId) async =>
      await _storage.read(_attestedForStorageKey) == _attestedFor(keyId);

  /// True only on iOS where the current OS/device actually supports App Attest (iOS 14+, and
  /// not every simulator configuration does — the simulator generally does not). This is not a
  /// generic "is some device attestation available" check.
  Future<bool> isSupported() async {
    if (!_isIOS()) return false;
    try {
      return await _channel.invokeMethod<bool>('isSupported') ?? false;
    } on PlatformException {
      return false;
    } on MissingPluginException {
      return false;
    }
  }

  /// Per-request proof for a time punch (see supabase/functions/time-clock-punch): an App
  /// Attest assertion whose clientDataHash is SHA-256([payloadBytes]), produced with this
  /// install's attested key. Returns the key id and assertion, or null when the device does not
  /// support App Attest, no key has been attested yet, or the OS refuses. Never throws.
  Future<({String keyId, Uint8List assertion})?> generateAssertion(
    Uint8List payloadBytes,
  ) async {
    if (!await isSupported()) return null;
    final keyId = await _storage.read(_keyIdStorageKey);
    if (keyId == null || keyId.isEmpty) return null;
    if (!await _isAttested(keyId)) return null;
    try {
      final assertion = await _channel.invokeMethod<Uint8List>(
        'generateAssertion',
        {'keyId': keyId, 'clientDataBytes': payloadBytes},
      );
      if (assertion == null) return null;
      return (keyId: keyId, assertion: assertion);
    } on PlatformException catch (error) {
      // The key did not survive (a restored device): the next sign-in makes a new one.
      if (error.details == _invalidKey) await _forgetKey();
      return null;
    } on MissingPluginException {
      return null;
    }
  }

  /// Runs the full attest-and-verify round trip. Returns `true` only if the server recorded a
  /// `valid` verdict for this attestation; `false` for every other outcome (unsupported
  /// device, network failure, expired/reused challenge, server rejection) — see class doc for
  /// why this never throws instead.
  Future<bool> attestDevice() async {
    if (!await isSupported()) return false;

    try {
      final cached = await _storage.read(_keyIdStorageKey);
      if (cached != null && await _isAttested(cached)) return true;

      final deviceId = await _getOrCreateDeviceId();

      final challengeResponse = await _client.functions.invoke(
        'device-attestation',
        body: {'action': 'challenge', 'platform': 'ios', 'device_id': deviceId},
      );
      final challengeToken =
          (challengeResponse.data as Map?)?['challenge'] as String?;
      if (challengeToken == null) return false;

      final nonceBytes = _extractNonceBytes(challengeToken);
      if (nonceBytes == null) return false;

      final attested = await _attestKey(nonceBytes);
      if (attested == null) return false;
      final (:keyId, :attestationObject) = attested;

      final verifyResponse = await _client.functions.invoke(
        'device-attestation',
        body: {
          'platform': 'ios',
          'device_id': deviceId,
          'key_id': keyId,
          'attestation_object': base64Encode(attestationObject),
          'challenge': challengeToken,
        },
      );
      final status = (verifyResponse.data as Map?)?['status'] as String?;
      if (status != 'valid') return false;
      await _storage.write(_keyIdStorageKey, keyId);
      await _storage.write(_attestedForStorageKey, _attestedFor(keyId));
      return true;
    } catch (_) {
      // Fail silently — see class doc. The `device_attestations` row the server inserts (if it
      // got that far) is the durable record of what actually happened; this boolean only tells
      // the immediate caller whether it's worth retrying later.
      return false;
    }
  }

  /// A stable, random per-install identifier — not a real hardware identifier (Apple and
  /// Google both restrict access to those); just a UUID persisted in secure storage so the
  /// same value is reused across launches. Binds a challenge/key to "this install" server-side.
  Future<String> _getOrCreateDeviceId() async {
    final existing = await _storage.read(_deviceIdStorageKey);
    if (existing != null && existing.isNotEmpty) return existing;

    final generated = const Uuid().v4();
    await _storage.write(_deviceIdStorageKey, generated);
    return generated;
  }

  /// Has Apple attest a key against [nonceBytes]. The key id is remembered only while Apple has
  /// not answered yet: once it has, the key cannot be attested again, so unless the server accepts
  /// it (see [attestDevice]) the next attempt starts with a new one.
  Future<({String keyId, Uint8List attestationObject})?> _attestKey(
    Uint8List nonceBytes,
  ) async {
    var keyId = await _storage.read(_keyIdStorageKey);
    final wasCached = keyId != null && keyId.isNotEmpty;
    for (var attempt = wasCached ? 0 : 1; attempt < 2; attempt++) {
      try {
        if (attempt == 1) {
          keyId = await _channel.invokeMethod<String>('generateKey');
          if (keyId == null) return null;
          await _storage.write(_keyIdStorageKey, keyId);
        }
        final object = await _channel.invokeMethod<Uint8List>('attestKey', {
          'keyId': keyId,
          'nonceBytes': nonceBytes,
        });
        await _forgetKey();
        return object == null
            ? null
            : (keyId: keyId!, attestationObject: object);
      } on PlatformException catch (error) {
        // Apple's guidance: try the same key again later when its server did not answer, and
        // discard the key after any other failure.
        if (error.details == _serverUnavailable) return null;
        await _forgetKey();
      }
    }
    return null;
  }

  Future<void> _forgetKey() async {
    await _storage.delete(_keyIdStorageKey);
    await _storage.delete(_attestedForStorageKey);
  }

  /// Parses the signed challenge token's unsigned payload segment to pull out the raw nonce
  /// bytes the server generated (see `signAttestationChallenge` in `_shared/crypto.ts`). The
  /// client never verifies the signature itself — it has no way to, the signing key is
  /// server-only — it only needs the nonce to compute `clientDataHash` correctly (done natively
  /// in AppAttestPlugin.swift, not here, so this file needs no SHA-256 dependency of its own).
  /// The server re-verifies the signature when this challenge comes back in step 2, so a
  /// tampered or forged token here just fails there instead of being trusted blindly.
  Uint8List? _extractNonceBytes(String challengeToken) {
    final parts = challengeToken.split('.');
    if (parts.length != 2) return null;
    try {
      final payloadJson = utf8.decode(base64.decode(_padBase64(parts[0])));
      final payload = jsonDecode(payloadJson) as Map<String, dynamic>;
      final nonceB64 = payload['nonce_b64'] as String?;
      if (nonceB64 == null) return null;
      return base64.decode(_padBase64(nonceB64));
    } catch (_) {
      return null;
    }
  }

  String _padBase64(String input) {
    final remainder = input.length % 4;
    if (remainder == 0) return input;
    return input + ('=' * (4 - remainder));
  }
}
