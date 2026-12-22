import 'package:flutter_test/flutter_test.dart';
import 'package:supabase_flutter/supabase_flutter.dart';
import 'package:venuewrangler_mobile/core/errors/app_error.dart';
import 'package:venuewrangler_mobile/features/workforce/data/workforce_repository.dart';
import 'package:venuewrangler_mobile/features/workforce/presentation/workforce_roster_screen.dart';

void main() {
  group('invite-member errors', () {
    AppError map(int status, String? code) => mapInviteFunctionException(
          FunctionException(
            status: status,
            details: code == null ? null : {'error': code},
          ),
        );

    test('a refused invite is a permission problem, not a retry', () {
      expect(map(403, 'invite_not_allowed'), isA<PermissionDeniedError>());
    });

    test('a saved invite whose email failed says the invite exists', () {
      expect(
        map(502, 'invite_saved_email_failed').message,
        contains('The invite was saved'),
      );
    });

    test('two-factor and database trouble each say what is wrong', () {
      expect(map(403, 'mfa_required'), isA<MfaRequiredError>());
      expect(
        map(503, 'temporarily_unavailable').message,
        "Couldn't send the invite right now. Wait a moment, then try again.",
      );
    });

    test('anything unexpected asks to retry', () {
      expect(
        map(503, null).message,
        'Invitation email was not sent. Please retry.',
      );
    });
  });

  group('revoke_invite errors', () {
    test('each RPC error gets its own message', () {
      expect(
        revokeInviteErrorMessage('invite_not_found'),
        'This invite no longer exists.',
      );
      expect(
        revokeInviteErrorMessage('invite_not_pending'),
        'This invite was already accepted or revoked.',
      );
      expect(
        revokeInviteErrorMessage('forbidden'),
        "You don't have permission to revoke this invite.",
      );
      expect(
        revokeInviteErrorMessage('connection reset'),
        'Could not revoke this invite. Please try again.',
      );
    });
  });
}
