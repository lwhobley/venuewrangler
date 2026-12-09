import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:supabase_flutter/supabase_flutter.dart';
import 'package:venuewrangler_mobile/core/auth/auth_providers.dart';
import 'package:venuewrangler_mobile/core/auth/auth_repository.dart';
import 'package:venuewrangler_mobile/features/auth/sign_in_screen.dart';

class _FakeAuthRepository implements AuthRepository {
  bool signInCalled = false;
  (String, String)? pinSignInArgs;
  AuthException? pinSignInError;

  @override
  Session? get currentSession => null;

  @override
  Future<void> signInWithPassword({
    required String email,
    required String password,
  }) async {
    signInCalled = true;
  }

  @override
  Future<void> signInWithPin({
    required String email,
    required String pin,
  }) async {
    if (pinSignInError != null) throw pinSignInError!;
    pinSignInArgs = (email, pin);
  }

  @override
  Future<bool> signUpWithPassword({
    required String email,
    required String password,
    Map<String, dynamic>? data,
  }) async =>
      false;

  String? resetEmail;

  @override
  Future<void> sendPasswordResetEmail(String email) async {
    resetEmail = email;
  }

  @override
  Future<void> updatePassword(String newPassword) async {}

  @override
  Future<void> signOut() async {}
}

void main() {
  testWidgets(
      'shows a validation error and does not sign in with an empty form', (
    tester,
  ) async {
    final fakeAuth = _FakeAuthRepository();

    await tester.pumpWidget(
      ProviderScope(
        overrides: [authRepositoryProvider.overrideWithValue(fakeAuth)],
        child: const MaterialApp(home: SignInScreen()),
      ),
    );

    await tester.tap(find.widgetWithText(FilledButton, 'Sign in'));
    await tester.pump();

    expect(find.text('Enter a valid email'), findsOneWidget);
    expect(fakeAuth.signInCalled, isFalse);
  });

  testWidgets('calls the auth repository with a valid email and password',
      (tester) async {
    final fakeAuth = _FakeAuthRepository();

    await tester.pumpWidget(
      ProviderScope(
        overrides: [authRepositoryProvider.overrideWithValue(fakeAuth)],
        child: const MaterialApp(home: SignInScreen()),
      ),
    );

    await tester.enterText(
      find.widgetWithText(TextFormField, 'Email'),
      'owner@example.com',
    );
    await tester.enterText(
      find.widgetWithText(TextFormField, 'Password'),
      'correct horse',
    );
    await tester.tap(find.widgetWithText(FilledButton, 'Sign in'));
    await tester.pumpAndSettle();

    expect(fakeAuth.signInCalled, isTrue);
  });

  testWidgets('validates and submits 4-digit Staff PIN sign-in',
      (tester) async {
    final fakeAuth = _FakeAuthRepository();

    await tester.pumpWidget(
      ProviderScope(
        overrides: [authRepositoryProvider.overrideWithValue(fakeAuth)],
        child: const MaterialApp(home: SignInScreen()),
      ),
    );

    await tester.tap(find.text('Staff PIN'));
    await tester.pumpAndSettle();

    await tester.enterText(
      find.widgetWithText(TextFormField, 'Email'),
      'staff@example.com',
    );
    await tester.enterText(
      find.byKey(const ValueKey('staff-pin-field')),
      '48',
    );
    await tester.tap(find.widgetWithText(FilledButton, 'Sign in'));
    await tester.pump();

    expect(find.text('Enter your 4-digit PIN'), findsOneWidget);
    expect(fakeAuth.pinSignInArgs, isNull);

    await tester.enterText(
      find.byKey(const ValueKey('staff-pin-field')),
      '4829',
    );
    await tester.tap(find.widgetWithText(FilledButton, 'Sign in'));
    await tester.pumpAndSettle();

    expect(fakeAuth.pinSignInArgs, ('staff@example.com', '4829'));
    expect(fakeAuth.signInCalled, isFalse);
  });
}
