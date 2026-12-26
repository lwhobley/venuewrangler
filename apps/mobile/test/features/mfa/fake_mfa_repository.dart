import 'package:supabase_flutter/supabase_flutter.dart';
import 'package:venuewrangler_mobile/core/auth/auth_repository.dart';

/// In-memory [MfaRepository] for widget and router tests.
class FakeMfaRepository implements MfaRepository {
  FakeMfaRepository({
    List<MfaFactor>? factors,
    this.required = false,
    this.aal1 = true,
  }) : factors = factors ?? [];

  List<MfaFactor> factors;
  bool required;
  bool aal1;
  Object? listFactorsError;
  Object? challengeError;

  /// When set, only this factor's codes are right.
  String? codesComeFrom;
  Object? verifyError;
  final challenges = <(String, String)>[];
  final verifications = <(String, String)>[];
  final unenrolled = <String>[];

  @override
  bool get challengeRequired => required;

  @override
  bool get isAal1 => aal1;

  @override
  Future<List<MfaFactor>> listFactors() async {
    if (listFactorsError != null) throw listFactorsError!;
    return factors;
  }

  @override
  Future<MfaEnrollment> enrollTotp({String? issuer}) async =>
      const MfaEnrollment(
        factorId: 'new-factor',
        secret: 'JBSWY3DPEHPK3PXP',
        uri: 'otpauth://totp/Venue%20Wrangler:me?secret=JBSWY3DPEHPK3PXP',
      );

  @override
  Future<void> verifyEnrollment({
    required String factorId,
    required String code,
  }) async {
    if (verifyError != null) throw verifyError!;
    verifications.add((factorId, code));
    factors = [MfaFactor(id: factorId, verified: true)];
  }

  @override
  Future<void> challenge({
    required String factorId,
    required String code,
  }) async {
    if (challengeError != null) throw challengeError!;
    challenges.add((factorId, code));
    if (codesComeFrom != null && codesComeFrom != factorId) {
      throw const AuthException(
        'Invalid TOTP code entered',
        code: 'mfa_verification_failed',
      );
    }
  }

  @override
  Future<void> unenroll(String factorId) async {
    unenrolled.add(factorId);
    factors = [
      for (final f in factors)
        if (f.id != factorId) f,
    ];
  }
}
