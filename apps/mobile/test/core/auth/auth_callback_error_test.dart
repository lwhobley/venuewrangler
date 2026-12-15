import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:supabase_flutter/supabase_flutter.dart';
import 'package:venuewrangler_mobile/core/auth/auth_providers.dart';
import 'package:venuewrangler_mobile/core/storage/secure_session_storage.dart';

class _MemoryStorage extends SecureSessionStorage {
  final map = <String, String>{};

  @override
  Future<String?> read(String key) async => map[key];

  @override
  Future<void> write(String key, String value) async => map[key] = value;

  @override
  Future<void> delete(String key) async => map.remove(key);
}

void main() {
  ProviderContainer container() {
    final container = ProviderContainer(
      overrides: [
        passwordRecoveryStorageProvider.overrideWithValue(_MemoryStorage()),
      ],
    );
    addTearDown(container.dispose);
    return container;
  }

  AsyncValue<AuthState> failed(Object error) =>
      AsyncValue<AuthState>.error(error, StackTrace.empty);

  const signedIn = AsyncValue<AuthState>.data(
    AuthState(AuthChangeEvent.signedIn, null),
  );

  test('an auth link that fails shows the expired-link notice', () async {
    final c = container();

    await applyPasswordRecoveryAuthChange(
      c.read,
      failed(const AuthException('Email link is invalid or has expired')),
    );

    expect(c.read(authCallbackErrorProvider), expiredAuthLinkMessage);
  });

  test('a token refresh that fails offline is not an expired link', () async {
    final c = container();

    await applyPasswordRecoveryAuthChange(
      c.read,
      failed(AuthRetryableFetchException(message: 'Failed host lookup')),
    );

    expect(c.read(authCallbackErrorProvider), isNull);
  });

  test('signing in clears the expired-link notice', () async {
    final c = container();
    c.read(authCallbackErrorProvider.notifier).state = expiredAuthLinkMessage;

    await applyPasswordRecoveryAuthChange(c.read, signedIn);

    expect(c.read(authCallbackErrorProvider), isNull);
  });

  test('an error after an earlier sign-in keeps its notice', () async {
    final c = container();

    // A stream error keeps the previous event as its value.
    await applyPasswordRecoveryAuthChange(
      c.read,
      failed(const AuthException('Email link is invalid or has expired'))
          .copyWithPrevious(signedIn),
    );

    expect(c.read(authCallbackErrorProvider), expiredAuthLinkMessage);
  });
}
