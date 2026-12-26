import 'package:flutter/foundation.dart';
import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:supabase_flutter/supabase_flutter.dart';

import 'app_secure_storage.dart';

/// [LocalStorage] backend that keeps the Supabase session (refresh token)
/// in encrypted storage instead of SharedPreferences/NSUserDefaults XML.
///
/// Wired in app/bootstrap.dart via
/// `FlutterAuthClientOptions(localStorage: SecureLocalStorage())`.
class SecureLocalStorage extends LocalStorage {
  SecureLocalStorage({
    FlutterSecureStorage storage = const AppSecureStorage(),
    this.persistSessionKey = 'supabase_persist_session',
    Future<bool> Function()? firstRunWipe,
  })  : _storage = storage,
        _firstRunWipe = firstRunWipe ?? wipeKeychainOnFirstInstallRun;

  final FlutterSecureStorage _storage;
  final String persistSessionKey;
  final Future<bool> Function() _firstRunWipe;

  /// Runs before Supabase reads the stored session, so a Keychain left behind by a previous
  /// install (iOS keeps it across uninstall) is cleared before it can resurrect a session.
  @override
  Future<void> initialize() async {
    await _firstRunWipe();
  }

  @override
  Future<bool> hasAccessToken() async {
    final value = await accessToken();
    return value != null && value.isNotEmpty;
  }

  /// A session that cannot be decrypted counts as signed out. This runs before the first frame,
  /// so an error here would leave the app blank on every launch until its data is cleared.
  @override
  Future<String?> accessToken() async {
    try {
      return await _storage.read(key: persistSessionKey);
    } catch (error) {
      // Browsers throw a DOMException here, which is not a Dart Exception.
      debugPrint('The stored session could not be read: $error');
      // In a browser its key is gone for good. A phone's keychain may only be busy, and works
      // again at the next launch.
      if (kIsWeb) {
        try {
          await _storage.delete(key: persistSessionKey);
        } catch (_) {
          // The next sign-in replaces it.
        }
      }
      return null;
    }
  }

  @override
  Future<void> removePersistedSession() =>
      _storage.delete(key: persistSessionKey);

  @override
  Future<void> persistSession(String persistSessionString) =>
      _storage.write(key: persistSessionKey, value: persistSessionString);
}
