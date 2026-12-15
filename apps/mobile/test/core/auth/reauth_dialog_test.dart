import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:supabase_flutter/supabase_flutter.dart';
import 'package:venuewrangler_mobile/core/auth/auth_providers.dart';
import 'package:venuewrangler_mobile/core/auth/auth_repository.dart';
import 'package:venuewrangler_mobile/core/auth/reauth_dialog.dart';

import '../../features/mfa/fake_mfa_repository.dart';

class _FakeAuthRepository implements AuthRepository {
  _FakeAuthRepository(this.session);

  final Session? session;
  final signIns = <(String, String)>[];

  @override
  Session? get currentSession => session;

  @override
  Future<void> signInWithPassword({
    required String email,
    required String password,
  }) async {
    if (password == 'wrong') {
      throw const AuthException('Invalid login credentials');
    }
    signIns.add((email, password));
  }

  @override
  Future<void> signInWithPin({
    required String email,
    required String pin,
  }) async {}

  @override
  Future<bool> signUpWithPassword({
    required String email,
    required String password,
    Map<String, dynamic>? data,
  }) async =>
      false;

  @override
  Future<void> sendPasswordResetEmail(String email) async {}

  @override
  Future<void> updatePassword(String newPassword) async {}

  @override
  Future<void> signOut() async {}
}

Session _session({
  Map<String, dynamic> appMetadata = const {
    'provider': 'email',
    'providers': ['email'],
  },
  List<Factor>? factors,
}) =>
    Session(
      accessToken: 'token',
      tokenType: 'bearer',
      user: User(
        id: 'u1',
        appMetadata: appMetadata,
        userMetadata: const {},
        aud: 'authenticated',
        createdAt: '2026-01-01T00:00:00Z',
        email: 'owner@example.com',
        factors: factors,
      ),
    );

void main() {
  bool? result;

  Future<void> pumpTrigger(
    WidgetTester tester, {
    required _FakeAuthRepository auth,
    FakeMfaRepository? mfa,
  }) async {
    result = null;
    await tester.pumpWidget(
      ProviderScope(
        overrides: [
          authRepositoryProvider.overrideWithValue(auth),
          mfaRepositoryProvider.overrideWithValue(mfa ?? FakeMfaRepository()),
        ],
        child: MaterialApp(
          home: Scaffold(
            body: Consumer(
              builder: (context, ref, _) => TextButton(
                onPressed: () async =>
                    result = await confirmPasswordReauth(context, ref),
                child: const Text('go'),
              ),
            ),
          ),
        ),
      ),
    );
  }

  testWidgets('skips the prompt for accounts without a password',
      (tester) async {
    await pumpTrigger(
      tester,
      auth: _FakeAuthRepository(
        _session(
          appMetadata: {
            'provider': 'google',
            'providers': ['google'],
          },
        ),
      ),
    );

    await tester.tap(find.text('go'));
    await tester.pumpAndSettle();

    expect(result, isTrue);
    expect(find.text('Confirm your password'), findsNothing);
  });

  testWidgets('skips the prompt when there is no session', (tester) async {
    await pumpTrigger(tester, auth: _FakeAuthRepository(null));

    await tester.tap(find.text('go'));
    await tester.pumpAndSettle();

    expect(result, isTrue);
  });

  testWidgets('the right password lets the action continue', (tester) async {
    final auth = _FakeAuthRepository(_session());
    await pumpTrigger(tester, auth: auth);

    await tester.tap(find.text('go'));
    await tester.pumpAndSettle();
    expect(find.text('Confirm your password'), findsOneWidget);

    await tester.enterText(find.byType(TextField), 'Correct-Horse-1');
    await tester.tap(find.text('Confirm'));
    await tester.pumpAndSettle();

    expect(result, isTrue);
    expect(auth.signIns, [('owner@example.com', 'Correct-Horse-1')]);
  });

  testWidgets('a wrong password keeps the dialog open and blocks the action',
      (tester) async {
    final auth = _FakeAuthRepository(_session());
    await pumpTrigger(tester, auth: auth);

    await tester.tap(find.text('go'));
    await tester.pumpAndSettle();
    await tester.enterText(find.byType(TextField), 'wrong');
    await tester.tap(find.text('Confirm'));
    await tester.pumpAndSettle();

    expect(find.text("That password isn't correct."), findsOneWidget);
    expect(result, isNull);

    await tester.tap(find.text('Cancel'));
    await tester.pumpAndSettle();
    expect(result, isFalse);
  });

  testWidgets('an account with an authenticator also needs a valid code',
      (tester) async {
    final auth = _FakeAuthRepository(
      _session(
        factors: [
          Factor(
            id: 'f1',
            friendlyName: 'Authenticator',
            factorType: FactorType.totp,
            status: FactorStatus.verified,
            createdAt: DateTime(2026),
            updatedAt: DateTime(2026),
          ),
        ],
      ),
    );
    final mfa = FakeMfaRepository();
    await pumpTrigger(tester, auth: auth, mfa: mfa);

    await tester.tap(find.text('go'));
    await tester.pumpAndSettle();
    expect(find.text('Authenticator code'), findsOneWidget);

    await tester.enterText(find.byType(TextField).first, 'Correct-Horse-1');
    await tester.enterText(find.byType(TextField).last, '123456');
    await tester.tap(find.text('Confirm'));
    await tester.pumpAndSettle();

    expect(result, isTrue);
    expect(mfa.challenges, [('f1', '123456')]);
  });

  testWidgets(
      'stale empty user.factors still requires TOTP when listFactors has one',
      (tester) async {
    final auth = _FakeAuthRepository(_session());
    final mfa = FakeMfaRepository(
      factors: [const MfaFactor(id: 'f-listed', verified: true)],
    );
    await pumpTrigger(tester, auth: auth, mfa: mfa);

    await tester.tap(find.text('go'));
    await tester.pumpAndSettle();
    expect(find.text('Authenticator code'), findsOneWidget);

    await tester.enterText(find.byType(TextField).first, 'Correct-Horse-1');
    await tester.enterText(find.byType(TextField).last, '654321');
    await tester.tap(find.text('Confirm'));
    await tester.pumpAndSettle();

    expect(result, isTrue);
    expect(mfa.challenges, [('f-listed', '654321')]);
  });

  testWidgets('aborts when MFA was required but AAL2 was not restored',
      (tester) async {
    final auth = _FakeAuthRepository(
      _session(
        factors: [
          Factor(
            id: 'f1',
            friendlyName: 'Authenticator',
            factorType: FactorType.totp,
            status: FactorStatus.verified,
            createdAt: DateTime(2026),
            updatedAt: DateTime(2026),
          ),
        ],
      ),
    );
    // challenge() succeeds in the fake, but challengeRequired stays true → AAL2 not restored.
    final mfa = FakeMfaRepository(required: true);
    await pumpTrigger(tester, auth: auth, mfa: mfa);

    await tester.tap(find.text('go'));
    await tester.pumpAndSettle();
    await tester.enterText(find.byType(TextField).first, 'Correct-Horse-1');
    await tester.enterText(find.byType(TextField).last, '123456');
    await tester.tap(find.text('Confirm'));
    await tester.pumpAndSettle();

    expect(result, isFalse);
  });

  testWidgets(
      'fails closed and shows the error when listFactors fails and user.factors '
      'cannot prove MFA status', (tester) async {
    final auth = _FakeAuthRepository(_session());
    final mfa = FakeMfaRepository()..listFactorsError = Exception('offline');
    await pumpTrigger(tester, auth: auth, mfa: mfa);

    await tester.tap(find.text('go'));
    await tester.pumpAndSettle();

    expect(result, isFalse);
    expect(find.text('Confirm your password'), findsNothing);
    expect(
      find.textContaining('Could not verify your two-step sign-in status'),
      findsOneWidget,
    );
    expect(auth.signIns, isEmpty);
  });

  testWidgets('a listFactors failure is harmless when user.factors has TOTP',
      (tester) async {
    final auth = _FakeAuthRepository(
      _session(
        factors: [
          Factor(
            id: 'f1',
            friendlyName: 'Authenticator',
            factorType: FactorType.totp,
            status: FactorStatus.verified,
            createdAt: DateTime(2026),
            updatedAt: DateTime(2026),
          ),
        ],
      ),
    );
    final mfa = FakeMfaRepository()..listFactorsError = Exception('offline');
    await pumpTrigger(tester, auth: auth, mfa: mfa);

    await tester.tap(find.text('go'));
    await tester.pumpAndSettle();
    expect(find.text('Authenticator code'), findsOneWidget);

    await tester.enterText(find.byType(TextField).first, 'Correct-Horse-1');
    await tester.enterText(find.byType(TextField).last, '123456');
    await tester.tap(find.text('Confirm'));
    await tester.pumpAndSettle();

    expect(result, isTrue);
  });

  testWidgets(
      'aborts when the session is left at AAL1 even though no factor was '
      'resolved before the dialog', (tester) async {
    final auth = _FakeAuthRepository(_session());
    final mfa = FakeMfaRepository(required: true);
    await pumpTrigger(tester, auth: auth, mfa: mfa);

    await tester.tap(find.text('go'));
    await tester.pumpAndSettle();
    await tester.enterText(find.byType(TextField), 'Correct-Horse-1');
    await tester.tap(find.text('Confirm'));
    await tester.pumpAndSettle();

    expect(result, isFalse);
  });

  testWidgets('sets reauthInProgress while the dialog is open', (tester) async {
    final auth = _FakeAuthRepository(_session());
    late ProviderContainer container;
    result = null;
    await tester.pumpWidget(
      ProviderScope(
        overrides: [
          authRepositoryProvider.overrideWithValue(auth),
          mfaRepositoryProvider.overrideWithValue(FakeMfaRepository()),
        ],
        child: Builder(
          builder: (context) {
            container = ProviderScope.containerOf(context);
            return MaterialApp(
              home: Consumer(
                builder: (context, ref, _) => TextButton(
                  onPressed: () async =>
                      result = await confirmPasswordReauth(context, ref),
                  child: const Text('go'),
                ),
              ),
            );
          },
        ),
      ),
    );

    await tester.tap(find.text('go'));
    await tester.pumpAndSettle();
    expect(container.read(reauthInProgressProvider), isTrue);

    await tester.tap(find.text('Cancel'));
    await tester.pumpAndSettle();
    expect(container.read(reauthInProgressProvider), isFalse);
    expect(result, isFalse);
  });

  testWidgets(
      'OAuth-only user with verified TOTP completes TOTP-only step-up without password',
      (tester) async {
    final oauthSession = _session(
      appMetadata: const {
        'provider': 'google',
        'providers': ['google'],
      },
    );
    final auth = _FakeAuthRepository(oauthSession);
    final mfa = FakeMfaRepository(
      factors: const [MfaFactor(id: 'f-oauth', verified: true)],
    );
    await pumpTrigger(tester, auth: auth, mfa: mfa);

    await tester.tap(find.text('go'));
    await tester.pumpAndSettle();

    expect(find.text('Current password'), findsNothing);
    expect(find.text('Authenticator code'), findsOneWidget);

    await tester.enterText(find.byType(TextField), '123456');
    await tester.tap(find.text('Confirm'));
    await tester.pumpAndSettle();

    expect(result, isTrue);
    expect(auth.signIns, isEmpty);
    expect(mfa.challenges, [('f-oauth', '123456')]);
  });
}
