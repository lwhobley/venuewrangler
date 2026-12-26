import 'package:flutter/foundation.dart'
    show TargetPlatform, defaultTargetPlatform, kIsWeb;
import 'package:supabase_flutter/supabase_flutter.dart';

/// The app's custom URL scheme reset link (registered in AndroidManifest.xml and Info.plist).
/// Any app can claim a custom scheme, so it is only used where no verified https link exists
/// (see [passwordResetRedirectFor]); the reset web page also uses it to hand off to the app.
const kPasswordResetRedirect = 'venuewrangler://reset-password';

/// The verified https reset link: an iOS Universal Link (`applinks:venuewrangler.com` in
/// Runner.entitlements, matched by site/.well-known/apple-app-site-association) that only this
/// app can open. supabase_flutter picks the link up, exchanges its code for a recovery session
/// (PKCE, so it must be opened on the device that asked for it) and emits
/// AuthChangeEvent.passwordRecovery; the router then holds the user on `/reset-password`.
const kPasswordResetUniversalLink = 'https://venuewrangler.com/reset-password';

/// Where the sign-up confirmation email sends a web user: back into the Flutter web app at
/// /app/ on whatever origin they signed up from, so supabase_flutter can exchange the PKCE
/// code (its verifier lives in this browser's storage) and the pending workspace gets created
/// straight away. Native sign-ups return `null` and fall back to the project's Site URL — the
/// link still confirms the address server-side, and the user then signs in in the app. The web
/// URL must be in the Supabase project's Auth → URL Configuration → Redirect URLs allow-list.
String? signUpEmailRedirect() => kIsWeb ? '${Uri.base.origin}/app/' : null;

/// Where the password-reset email sends the user, per platform. Every value returned here
/// must be in the Supabase project's Auth → URL Configuration → Redirect URLs allow-list.
///
/// - Web: the Flutter web app at `/app/` on the origin the request was made from. The PKCE
///   verifier lives in this browser's storage, so the link has to open here, and the static
///   site serves nothing at `/reset-password` that could finish the exchange.
/// - iOS: [kPasswordResetUniversalLink], a Universal Link only this app can claim.
/// - Android: [kPasswordResetUniversalLink] as a verified App Link.
/// - Any other native target: [kPasswordResetRedirect], the custom scheme.
String passwordResetRedirectFor({
  required bool isWeb,
  required TargetPlatform platform,
  required String webOrigin,
}) {
  if (isWeb) return '$webOrigin/app/';
  return switch (platform) {
    // Verified links only this app can open: an iOS Universal Link and an Android App Link
    // (android:autoVerify on /reset-password, site/.well-known/assetlinks.json). If Android
    // has not verified the link, it opens site/reset-password/, which hands the code to the
    // app; the code is useless on any other device (PKCE).
    TargetPlatform.iOS || TargetPlatform.android => kPasswordResetUniversalLink,
    _ => kPasswordResetRedirect,
  };
}

/// [passwordResetRedirectFor] for the platform this build is running on.
String passwordResetRedirect() => passwordResetRedirectFor(
      isWeb: kIsWeb,
      platform: defaultTargetPlatform,
      webOrigin: kIsWeb ? Uri.base.origin : '',
    );

/// The project's password policy (Supabase Auth: 12+ chars with lower, upper, digit and symbol,
/// matching `supabase/config.toml`'s minimum_password_length = 12 and
/// password_requirements = "lower_upper_letters_digits_symbols"), checked client-side so the
/// user sees what's wrong before a round trip.
String? passwordPolicyProblem(String password) {
  if (password.length < 12) return 'Use at least 12 characters';
  if (!RegExp('[a-z]').hasMatch(password)) return 'Add a lowercase letter';
  if (!RegExp('[A-Z]').hasMatch(password)) return 'Add an uppercase letter';
  if (!RegExp('[0-9]').hasMatch(password)) return 'Add a number';
  if (!RegExp(r'[^A-Za-z0-9]').hasMatch(password)) return 'Add a symbol';
  return null;
}

/// Supabase Auth refuses a password change (`secure_password_change`) with this code when the
/// session is more than 24 hours old.
const passwordReauthRequiredCode = 'reauthentication_needed';

/// UI/controllers depend on this interface, never on `SupabaseClient` directly — per the
/// migration plan's requirement that "UI does not directly call Supabase clients." The only
/// implementation today is [SupabaseAuthRepository]; a fake implementation backs widget
/// tests.
abstract interface class AuthRepository {
  Session? get currentSession;

  Future<void> signInWithPassword({
    required String email,
    required String password,
  });

  /// Signs in an eligible non-owner staff member with their email and 4-digit
  /// login PIN via the `pin-sign-in` Edge Function + one-time magic-link OTP.
  Future<void> signInWithPin({
    required String email,
    required String pin,
  });

  /// Returns `true` if signing up also returned a usable session (email confirmation is off
  /// for this project), `false` if the account needs email confirmation before it can sign in.
  /// [data] is stashed as Supabase Auth user metadata and comes back on `User.userMetadata` —
  /// used by [pendingWorkspaceCreationTriggerProvider] to finish creating a workspace once a
  /// session exists, whether that's immediately or after the user confirms their email later.
  Future<bool> signUpWithPassword({
    required String email,
    required String password,
    Map<String, dynamic>? data,
  });

  /// Emails a reset link that opens the app ([passwordResetRedirect]); tapping it signs the
  /// user in with a recovery session and the app asks for a new password.
  Future<void> sendPasswordResetEmail(String email);

  /// Sets a new password for the signed-in (or recovery-session) user.
  Future<void> updatePassword(String newPassword);

  Future<void> signOut();
}

class SupabaseAuthRepository implements AuthRepository {
  const SupabaseAuthRepository(this._client, {this.onStalePasswordFlag});

  final SupabaseClient _client;

  /// Called with the current access token when the password was changed but the session could
  /// not be refreshed, so that session still carries the old `must_change_password` flag.
  final void Function(String accessToken)? onStalePasswordFlag;

  @override
  Session? get currentSession => _client.auth.currentSession;

  @override
  Future<void> signInWithPassword({
    required String email,
    required String password,
  }) async {
    await _client.auth.signInWithPassword(email: email, password: password);
  }

  @override
  Future<void> signInWithPin({
    required String email,
    required String pin,
  }) async {
    final FunctionResponse response;
    try {
      response = await _client.functions.invoke(
        'pin-sign-in',
        body: {'email': email.trim(), 'pin': pin.trim()},
      );
    } on FunctionException catch (error) {
      throw _mapPinSignInException(error);
    }

    final data = response.data;
    final tokenHash = data is Map ? data['token_hash'] as String? : null;
    if (tokenHash == null || tokenHash.isEmpty) {
      throw const AuthException(
        'Could not sign in with PIN. Please try again.',
      );
    }

    await _client.auth.verifyOTP(
      type: OtpType.magiclink,
      tokenHash: tokenHash,
    );
  }

  AuthException _mapPinSignInException(FunctionException error) {
    final details = error.details;
    final code = details is Map ? details['error'] as String? : null;

    // 429 only comes from the request rate limit (15-minute window); a locked PIN answers
    // like a wrong one so the server never reveals which emails belong to staff.
    if (code == 'rate_limited' || error.status == 429) {
      return const AuthException(
        'Too many sign-in attempts. Try again in 15 minutes, or ask your manager to reset your PIN.',
      );
    }
    if (code == 'invalid_credentials' || error.status == 401) {
      return const AuthException(
        'Incorrect email or PIN. Repeated wrong PINs lock your PIN; ask your manager to reset it. '
        'Organization owners and admins sign in with password.',
      );
    }
    if (code == 'invalid_request' || error.status == 400) {
      return const AuthException('Enter your email and 4-digit PIN.');
    }
    return const AuthException(
      'PIN sign-in is temporarily unavailable. Try password sign-in or try again shortly.',
    );
  }

  @override
  Future<bool> signUpWithPassword({
    required String email,
    required String password,
    Map<String, dynamic>? data,
  }) async {
    final response = await _client.auth.signUp(
      email: email,
      password: password,
      data: data,
      emailRedirectTo: signUpEmailRedirect(),
    );
    return response.session != null;
  }

  @override
  Future<void> sendPasswordResetEmail(String email) async {
    await _client.auth.resetPasswordForEmail(
      email,
      redirectTo: passwordResetRedirect(),
    );
  }

  @override
  Future<void> updatePassword(String newPassword) async {
    // The admin-set "change your starting password" flag lives in app_metadata, which only
    // the server can write: a database trigger on auth.users clears it when the password
    // actually changes. updateUser's response is the user as Auth loaded it before the write,
    // so it still carries the flag: refresh the session to load the cleared metadata. If that
    // fails the password is still changed, so report the stale flag instead of an error.
    try {
      await _client.auth.updateUser(UserAttributes(password: newPassword));
    } on AuthException catch (error) {
      if (error.code != passwordReauthRequiredCode) rethrow;
      throw AuthException(
        'You signed in more than a day ago. Sign out, sign in again, then '
        'change your password.',
        statusCode: error.statusCode,
        code: error.code,
      );
    }
    final token = currentSession?.accessToken;
    try {
      await _client.auth.refreshSession();
    } catch (_) {}
    // Compared rather than caught: the client can also hand back the old session.
    if (token != null && currentSession?.accessToken == token) {
      onStalePasswordFlag?.call(token);
    }
  }

  @override
  Future<void> signOut() async {
    await _client.auth.signOut();
  }
}

/// A TOTP authenticator the user has enrolled (or started enrolling).
class MfaFactor {
  const MfaFactor({
    required this.id,
    required this.verified,
    this.friendlyName,
    this.createdAt,
  });

  final String id;
  final bool verified;
  final String? friendlyName;
  final DateTime? createdAt;
}

/// What the user needs to add a new authenticator. The QR code Supabase returns is an SVG and
/// no SVG renderer is a dependency, so the app shows the otpauth [secret] (and [uri]) instead.
class MfaEnrollment {
  const MfaEnrollment({
    required this.factorId,
    required this.secret,
    required this.uri,
  });

  final String factorId;
  final String secret;
  final String uri;
}

/// TOTP multi-factor authentication on top of `supabase.auth.mfa`. A separate interface from
/// [AuthRepository] so sign-in-only fakes do not have to stub it.
/// Answers a challenge with [code] from whichever of the person's authenticators made it. The
/// code itself does not say which one, and someone with two (a phone and a spare) uses either.
Future<void> challengeAnyFactor(
  MfaRepository mfa, {
  required List<String> factorIds,
  required String code,
}) async {
  for (final (index, id) in factorIds.indexed) {
    try {
      return await mfa.challenge(factorId: id, code: code);
    } on AuthRetryableFetchException {
      rethrow;
    } on AuthException catch (error) {
      // Only a wrong code is worth trying on the next one, not a rate limit or an outage.
      final text = '${error.message} ${error.code}'.toLowerCase();
      final wrongCode = text.contains('mfa_verification_failed') ||
          (text.contains('invalid') &&
              (text.contains('code') || text.contains('totp')));
      if (!wrongCode || index == factorIds.length - 1) rethrow;
    }
  }
}

abstract interface class MfaRepository {
  /// True when the session is at AAL1 but the account has a verified factor, so the person must
  /// complete an authenticator challenge before using the app. Reads the session JWT: no
  /// network call.
  bool get challengeRequired;

  /// True when the current session's JWT is at AAL1 (identity verified with a single factor).
  bool get isAal1;

  /// Verified and unverified TOTP factors, refreshed from the server.
  Future<List<MfaFactor>> listFactors();

  /// Starts enrolling a TOTP factor (dropping abandoned unverified ones first). The factor only
  /// counts once [verifyEnrollment] succeeds.
  Future<MfaEnrollment> enrollTotp({String? issuer});

  /// Confirms the first code from the authenticator, activating the factor and upgrading the
  /// session to AAL2.
  Future<void> verifyEnrollment({
    required String factorId,
    required String code,
  });

  /// Answers a sign-in challenge for [factorId], upgrading the session to AAL2.
  Future<void> challenge({required String factorId, required String code});

  /// Removes a factor. The server requires an AAL2 session for this.
  Future<void> unenroll(String factorId);
}

class SupabaseMfaRepository implements MfaRepository {
  const SupabaseMfaRepository(this._client);

  final SupabaseClient _client;

  GoTrueMFAApi get _mfa => _client.auth.mfa;

  @override
  bool get challengeRequired {
    if (_client.auth.currentSession == null) return false;
    final aal = _mfa.getAuthenticatorAssuranceLevel();
    if (aal.currentLevel == AuthenticatorAssuranceLevels.aal1 &&
        aal.nextLevel == AuthenticatorAssuranceLevels.aal2) {
      return true;
    }
    // Fail closed for recovery (and any) AAL1 session whose JWT omitted nextLevel=aal2
    // but whose user object still lists a verified TOTP factor — otherwise password
    // recovery becomes an MFA bypass (M11).
    if (aal.currentLevel == AuthenticatorAssuranceLevels.aal1) {
      final factors = _client.auth.currentSession?.user.factors ?? const [];
      return factors.any(
        (f) =>
            f.factorType == FactorType.totp &&
            f.status == FactorStatus.verified,
      );
    }
    return false;
  }

  @override
  bool get isAal1 {
    if (_client.auth.currentSession == null) return false;
    return _mfa.getAuthenticatorAssuranceLevel().currentLevel ==
        AuthenticatorAssuranceLevels.aal1;
  }

  @override
  Future<List<MfaFactor>> listFactors() async {
    final response = await _mfa.listFactors();
    return [
      for (final factor in response.all)
        if (factor.factorType == FactorType.totp)
          MfaFactor(
            id: factor.id,
            verified: factor.status == FactorStatus.verified,
            friendlyName: factor.friendlyName,
            createdAt: factor.createdAt,
          ),
    ];
  }

  @override
  Future<MfaEnrollment> enrollTotp({String? issuer}) async {
    // An abandoned enrollment would otherwise block a retry (and linger as an unverified row).
    for (final factor in await listFactors()) {
      if (!factor.verified) await _mfa.unenroll(factor.id);
    }
    final response = await _mfa.enroll(
      issuer: issuer,
      friendlyName: 'Authenticator ${DateTime.now().millisecondsSinceEpoch}',
    );
    final totp = response.totp;
    if (totp == null) {
      throw const AuthException('Authenticator setup is unavailable.');
    }
    return MfaEnrollment(
      factorId: response.id,
      secret: totp.secret,
      uri: totp.uri,
    );
  }

  @override
  Future<void> verifyEnrollment({
    required String factorId,
    required String code,
  }) async {
    await _mfa.challengeAndVerify(factorId: factorId, code: code);
  }

  @override
  Future<void> challenge({
    required String factorId,
    required String code,
  }) async {
    await _mfa.challengeAndVerify(factorId: factorId, code: code);
  }

  @override
  Future<void> unenroll(String factorId) async {
    await _mfa.unenroll(factorId);
  }
}
