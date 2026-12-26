import 'dart:async';
import 'dart:io';

import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:supabase_flutter/supabase_flutter.dart';
import 'package:venuewrangler_mobile/core/auth/auth_providers.dart';
import 'package:venuewrangler_mobile/core/auth/auth_repository.dart';
import 'package:venuewrangler_mobile/core/auth/sign_out_service.dart';
import 'package:venuewrangler_mobile/core/network/supabase_providers.dart';
import 'package:venuewrangler_mobile/core/offline/offline_queue_providers.dart';
import 'package:venuewrangler_mobile/core/offline/offline_queue_store.dart';
import 'package:venuewrangler_mobile/core/offline/pending_mutation.dart';
import 'package:venuewrangler_mobile/core/storage/secure_session_storage.dart';
import 'package:venuewrangler_mobile/features/notifications/application/notifications_providers.dart';
import 'package:venuewrangler_mobile/features/notifications/application/push_registration_service.dart';
import 'package:venuewrangler_mobile/features/notifications/data/notifications_repository.dart';

class _Store implements OfflineQueueStore {
  List<PendingMutation> saved = const [];

  @override
  Future<List<PendingMutation>> loadAll() async => saved;

  @override
  Future<void> saveAll(List<PendingMutation> mutations) async {
    saved = mutations;
  }
}

/// Order of server calls across the fakes, to check revocation happens while signed in.
final _calls = <String>[];

class _Notifications implements NotificationsRepository {
  _Notifications({this.failRevocation = false});

  final bool failRevocation;
  final revoked = <(String, String?)>[];

  @override
  Future<void> unregisterPushToken(
    String token, {
    String? revocationSecret,
  }) async {
    if (failRevocation) throw StateError('offline');
    revoked.add((token, revocationSecret));
    _calls.add('revoke');
  }

  @override
  dynamic noSuchMethod(Invocation invocation) => throw UnimplementedError();
}

class _Auth implements AuthRepository {
  _Auth({this.failSignOut = false});

  Session? session;
  final bool failSignOut;
  int signOutCalls = 0;

  /// The real client drops the local session before it calls the server, so even a failed
  /// signOut leaves nobody signed in. True models a client whose session survives a failure.
  bool sessionSurvivesFailure = false;

  @override
  Session? get currentSession => session;

  @override
  Future<void> signOut() async {
    signOutCalls++;
    _calls.add('signOut');
    if (!(failSignOut && sessionSurvivesFailure)) session = null;
    if (failSignOut) throw StateError('network');
  }

  @override
  dynamic noSuchMethod(Invocation invocation) => throw UnimplementedError();
}

Session _session(String userId) => Session(
      accessToken: 'access',
      tokenType: 'bearer',
      user: User(
        id: userId,
        appMetadata: const {},
        userMetadata: const {},
        aud: 'authenticated',
        createdAt: '2026-01-01T00:00:00Z',
      ),
    );

PendingMutation _queued(String id, String? userId) => PendingMutation(
      id: id,
      kind: 'test_kind',
      payload: {'value': id},
      createdAt: DateTime(2026),
      userId: userId,
    );

void main() {
  late _Store store;
  late _Notifications notifications;
  late _Auth auth;
  late int pickerCleanups;
  late StreamController<AuthState> authEvents;
  String? currentUser;

  Future<ProviderContainer> makeContainer({
    bool failRevocation = false,
    bool failSignOut = false,
    Map<String, MutationHandler> handlers = const {},
  }) async {
    _calls.clear();
    notifications = _Notifications(failRevocation: failRevocation);
    auth = _Auth(failSignOut: failSignOut);
    final container = ProviderContainer(
      overrides: [
        offlineQueueStoreProvider.overrideWithValue(store),
        offlineQueueHandlersProvider.overrideWithValue(handlers),
        notificationsRepositoryProvider.overrideWithValue(notifications),
        pushRegistrationServiceProvider.overrideWith(
          (ref) => PushRegistrationService(
            repository: notifications,
            isIOS: () => false,
            isAndroid: () => false,
          ),
        ),
        authRepositoryProvider.overrideWithValue(auth),
        currentUserIdProvider.overrideWith((ref) => currentUser),
        authStateChangesProvider.overrideWith((ref) => authEvents.stream),
        pickerTemporaryFilesCleanerProvider
            .overrideWithValue(() async => pickerCleanups++),
      ],
    );
    addTearDown(container.dispose);
    await container.read(offlineQueueControllerProvider.notifier).ready;
    return container;
  }

  setUp(() {
    store = _Store()
      ..saved = [
        _queued('a-pending', 'user-a'),
        _queued('b-pending', 'user-b'),
      ];
    FlutterSecureStorage.setMockInitialValues({
      registeredPushTokenStorageKey: 'device-token',
      pushInstallationSecretStorageKey: 'install-secret',
      'supabase_persist_session': 'session-json',
      'floor_draft_user-a_plan': '{"tables": []}',
      'floor_draft_user-b_plan': '{"tables": [{"id": "b"}]}',
      'theme_mode': 'dark',
    });
    pickerCleanups = 0;
    currentUser = 'user-a';
    authEvents = StreamController<AuthState>.broadcast();
    addTearDown(authEvents.close);
  });

  Future<Map<String, String>> storedValues() =>
      const FlutterSecureStorage().readAll();

  group('signOutAndClearScopedData (UI sign-out)', () {
    test('revokes the push token, prunes the queue, wipes storage, signs out',
        () async {
      final container = await makeContainer();

      await signOutAndClearScopedData(container);

      expect(notifications.revoked, [('device-token', 'install-secret')]);
      expect(store.saved.map((m) => m.id), ['b-pending']);
      expect(pickerCleanups, 1);
      final values = await storedValues();
      expect(values.containsKey(registeredPushTokenStorageKey), isFalse);
      expect(values.containsKey('supabase_persist_session'), isFalse);
      expect(values.containsKey('floor_draft_user-a_plan'), isFalse);
      // Other accounts' floor drafts survive on a shared device.
      expect(values['floor_draft_user-b_plan'], '{"tables": [{"id": "b"}]}');
      // Device-level settings and the install secret survive.
      expect(values['theme_mode'], 'dark');
      expect(values[pushInstallationSecretStorageKey], 'install-secret');
      expect(auth.signOutCalls, 1);
    });

    test('revokes the push token before ending the session', () async {
      final container = await makeContainer();

      await signOutAndClearScopedData(container);

      // The revoke RPCs are granted only to authenticated callers, so revoking after
      // signOut() would fail and leave the device receiving this account's notifications.
      expect(_calls, ['revoke', 'signOut']);
    });

    test('a failed revocation is queued for the next sign-in, not lost',
        () async {
      final container = await makeContainer(failRevocation: true);

      await signOutAndClearScopedData(container);

      final values = await storedValues();
      expect(values[pendingPushTokenRevocationStorageKey], 'device-token');
      expect(values.containsKey(registeredPushTokenStorageKey), isFalse);
      expect(auth.signOutCalls, 1);
    });

    test('a failing step never stops the others or the sign-out', () async {
      final container = await makeContainer();
      final failing = ProviderContainer(
        parent: container,
        overrides: [
          pickerTemporaryFilesCleanerProvider
              .overrideWithValue(() async => throw StateError('no channel')),
        ],
      );
      addTearDown(failing.dispose);

      await signOutAndClearScopedData(failing);

      expect(store.saved.map((m) => m.id), ['b-pending']);
      expect(
        (await storedValues()).containsKey('supabase_persist_session'),
        isFalse,
      );
      expect(auth.signOutCalls, 1);
    });

    test('a failed signOut leaves the queue and drafts intact', () async {
      final container = await makeContainer(failSignOut: true);
      auth
        ..session = _session('user-a')
        ..sessionSurvivesFailure = true;

      await expectLater(
        signOutAndClearScopedData(container),
        throwsStateError,
      );

      expect(auth.signOutCalls, 1);
      expect(pickerCleanups, 0);
      expect(store.saved.map((m) => m.id).toSet(), {'a-pending', 'b-pending'});
      final values = await storedValues();
      expect(values['floor_draft_user-a_plan'], '{"tables": []}');
      expect(values['supabase_persist_session'], 'session-json');
    });

    test(
        'a signOut that fails after the local session is gone (offline) still '
        'completes: the person is signed out, so the cleanup runs', () async {
      final container = await makeContainer(failSignOut: true);
      auth.session = _session('user-a');

      await signOutAndClearScopedData(container);

      expect(auth.currentSession, isNull);
      expect(pickerCleanups, 1);
      expect(store.saved.map((m) => m.id), ['b-pending']);
      final values = await storedValues();
      expect(values.containsKey('supabase_persist_session'), isFalse);
      expect(values.containsKey('floor_draft_user-a_plan'), isFalse);
    });

    test('queued work gets one chance to sync before the session ends',
        () async {
      final flushed = <String>[];
      final container = await makeContainer(
        handlers: {
          'test_kind': (payload) async {
            _calls.add('flush');
            flushed.add(payload['value'] as String);
            return const MutationResult(MutationOutcome.applied);
          },
        },
      );

      await signOutAndClearScopedData(container);

      // Only this user's entry, and while the session can still authorize it.
      expect(flushed, ['a-pending']);
      expect(_calls, ['flush', 'revoke', 'signOut']);
    });

    test('a sync that hangs does not hold up the sign-out', () async {
      final container = await makeContainer(
        handlers: {'test_kind': (_) => Completer<MutationResult>().future},
      );

      await signOutAndClearScopedData(
        container,
        flushTimeout: const Duration(milliseconds: 10),
      );

      expect(auth.signOutCalls, 1);
      expect(store.saved.map((m) => m.id), ['b-pending']);
    });
  });

  group('serverSignOutCleanupProvider (server-initiated sign-out)', () {
    Future<void> emit(AuthChangeEvent event, Session? session) async {
      authEvents.add(AuthState(event, session));
      await pumpEventQueue(times: 50);
    }

    test('runs every cleanup step when the session ends on its own', () async {
      final container = await makeContainer();
      container.read(serverSignOutCleanupProvider);
      await emit(AuthChangeEvent.signedIn, _session('user-a'));
      currentUser = null; // the session is gone by the time signedOut arrives

      await emit(AuthChangeEvent.signedOut, null);

      expect(notifications.revoked, [('device-token', 'install-secret')]);
      // Nobody chose to throw this work away: it waits for their next sign-in.
      expect(store.saved.map((m) => m.id), ['a-pending', 'b-pending']);
      expect(pickerCleanups, 1);
      final values = await storedValues();
      expect(values.containsKey('supabase_persist_session'), isFalse);
      expect(values.containsKey('floor_draft_user-a_plan'), isTrue);
      expect(values['floor_draft_user-b_plan'], '{"tables": [{"id": "b"}]}');
      expect(values['theme_mode'], 'dark');
    });

    test('an unreachable server leaves the revocation queued', () async {
      final container = await makeContainer(failRevocation: true);
      container.read(serverSignOutCleanupProvider);
      await emit(AuthChangeEvent.signedIn, _session('user-a'));

      await emit(AuthChangeEvent.signedOut, null);

      expect(
        (await storedValues())[pendingPushTokenRevocationStorageKey],
        'device-token',
      );
    });

    test('a UI sign-out is not cleaned up a second time by the listener',
        () async {
      final container = await makeContainer();
      container.read(serverSignOutCleanupProvider);
      await emit(AuthChangeEvent.signedIn, _session('user-a'));

      await signOutAndClearScopedData(container);
      await emit(AuthChangeEvent.signedOut, null);

      expect(notifications.revoked, hasLength(1));
      expect(pickerCleanups, 1);
    });

    test('the next session is cleaned up again after signing back in',
        () async {
      final container = await makeContainer();
      container.read(serverSignOutCleanupProvider);
      await emit(AuthChangeEvent.signedIn, _session('user-a'));
      await emit(AuthChangeEvent.signedOut, null);
      expect(pickerCleanups, 1);

      await emit(AuthChangeEvent.signedIn, _session('user-b'));
      await emit(AuthChangeEvent.signedOut, null);

      expect(pickerCleanups, 2);
      expect(store.saved, hasLength(2));
    });

    test('a failed UI sign-out still allows the listener to clean up later',
        () async {
      final container = await makeContainer(failSignOut: true);
      auth
        ..session = _session('user-a')
        ..sessionSurvivesFailure = true;
      container.read(serverSignOutCleanupProvider);
      await emit(AuthChangeEvent.signedIn, _session('user-a'));

      await expectLater(
        signOutAndClearScopedData(container),
        throwsStateError,
      );
      expect(pickerCleanups, 0);
      expect(store.saved.map((m) => m.id).toSet(), {'a-pending', 'b-pending'});

      await emit(AuthChangeEvent.signedOut, null);

      expect(pickerCleanups, 1);
      expect(store.saved.map((m) => m.id), ['a-pending', 'b-pending']);
    });

    test('the signed-out event of a UI sign-out still discards their work',
        () async {
      final container = await makeContainer();
      container.read(serverSignOutCleanupProvider);
      await emit(AuthChangeEvent.signedIn, _session('user-a'));
      container.read(signOutCleanupGateProvider).discardUnsent = true;

      await emit(AuthChangeEvent.signedOut, null);

      expect(store.saved.map((m) => m.id), ['b-pending']);
    });

    test(
        'a signed-out event with no known owner keeps stamped entries and '
        'drops only null-owner orphans', () async {
      store.saved = [
        _queued('a-pending', 'user-a'),
        _queued('b-pending', 'user-b'),
        _queued('orphan', null),
      ];
      final container = await makeContainer();
      container.read(serverSignOutCleanupProvider);
      currentUser = null;

      await emit(AuthChangeEvent.signedOut, null);

      expect(pickerCleanups, 1);
      expect(
        container
            .read(offlineQueueControllerProvider)
            .pending
            .map((m) => m.id)
            .toSet(),
        {'a-pending', 'b-pending'},
      );
    });
  });

  test('the owner is seeded from an existing session at startup', () async {
    final container = await makeContainer();
    auth.session = _session('user-a');
    container.read(serverSignOutCleanupProvider);
    currentUser = null;

    await runSignOutCleanup(container);

    expect(pickerCleanups, 1);
    expect(
      (await storedValues()).containsKey('supabase_persist_session'),
      isFalse,
    );
  });

  group('confirmAndSignOut', () {
    Future<void> tapSignOut(
      WidgetTester tester,
      ProviderContainer container,
    ) async {
      await tester.pumpWidget(
        UncontrolledProviderScope(
          container: container,
          child: MaterialApp(
            home: Builder(
              builder: (context) => TextButton(
                onPressed: () => confirmAndSignOut(context),
                child: const Text('Sign out'),
              ),
            ),
          ),
        ),
      );
      await tester.tap(find.text('Sign out'));
      await tester.pumpAndSettle();
    }

    testWidgets('asks before deleting what could not be sent', (tester) async {
      final container = await makeContainer(
        handlers: {
          'test_kind': (_) async => throw const SocketException('offline'),
        },
      );
      await tapSignOut(tester, container);
      expect(find.text("1 change hasn't been sent"), findsOneWidget);
      await tester.tap(find.text('Stay signed in'));
      await tester.pumpAndSettle();
      expect(_calls, isNot(contains('signOut')));
      expect(store.saved, hasLength(2));

      await tapSignOut(tester, container);
      await tester.tap(find.text('Sign out and delete'));
      await tester.pumpAndSettle();
      expect(_calls, contains('signOut'));
      expect(store.saved.map((m) => m.id), ['b-pending']);
    });

    testWidgets('does not ask when everything was sent', (tester) async {
      final container = await makeContainer(
        handlers: {
          'test_kind': (_) async =>
              const MutationResult(MutationOutcome.applied),
        },
      );
      await const FlutterSecureStorage().delete(key: 'floor_draft_user-a_plan');
      await tapSignOut(tester, container);
      expect(find.byType(AlertDialog), findsNothing);
      expect(_calls, contains('signOut'));
    });

    testWidgets('waiting photos survive a session that ended by itself on iOS',
        (tester) async {
      debugDefaultTargetPlatformOverride = TargetPlatform.iOS;
      final container = await makeContainer();
      await signOutAndClearScopedData(container, discardUnsent: false);
      expect(pickerCleanups, 0);
      debugDefaultTargetPlatformOverride = null;
    });

    testWidgets('asks about an unpublished floor plan too', (tester) async {
      final container = await makeContainer(
        handlers: {
          'test_kind': (_) async =>
              const MutationResult(MutationOutcome.applied),
        },
      );
      await tapSignOut(tester, container);
      expect(
        find.text("Your floor plan changes aren't published"),
        findsOneWidget,
      );
      await tester.tap(find.text('Stay signed in'));
      await tester.pumpAndSettle();
      expect(_calls, isNot(contains('signOut')));
      expect(
        (await storedValues()).containsKey('floor_draft_user-a_plan'),
        isTrue,
      );
    });
  });
}
