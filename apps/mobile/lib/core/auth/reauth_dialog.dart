import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:supabase_flutter/supabase_flutter.dart';

import 'auth_providers.dart';
import 'auth_repository.dart';

/// Step-up for destructive or credential-changing actions (delete account, change password,
/// MFA unenroll): asks the signed-in person to re-enter their current password before the
/// action runs.
///
/// Returns `true` when the action may proceed: the password was confirmed, or the account has
/// no password to confirm (OAuth-only sign-in, or no email on file), in which case the dialog
/// is skipped. Returns `false` if the person cancels, if the account's authenticator status
/// cannot be determined (the error is shown in a snackbar), or if MFA was required and AAL2 was
/// not restored after the dialog.
///
/// Confirming signs in again with the same email, which issues a fresh session at AAL1. When
/// the account has a verified authenticator the dialog therefore also asks for a code and
/// answers the challenge so the session returns to AAL2. While the dialog is open,
/// [reauthInProgressProvider] suspends the router's `/mfa-challenge` redirect so the step-up
/// UI is not torn away mid-flow.
Future<bool> confirmPasswordReauth(
  BuildContext context,
  WidgetRef ref, {
  String title = 'Confirm your password',
  String reason = 'Enter your current password to continue.',
}) async {
  final user = ref.read(authRepositoryProvider).currentSession?.user;
  // Fail closed: if no signed-in session exists, never allow a gated action to proceed.
  if (user == null) return false;

  final email = user.email;
  final needsPassword = email != null && email.isNotEmpty && _hasPassword(user);

  final mfa = ref.read(mfaRepositoryProvider);
  // Prefer a live factor list over session user.factors — that list can be empty/stale
  // while the account still has a verified authenticator (H6).
  final List<String> totpFactorIds;
  try {
    totpFactorIds = await _resolveVerifiedTotpFactorIds(user, mfa);
  } catch (_) {
    // Fail closed: without proof of the MFA status, step-up could end at AAL1.
    if (context.mounted) {
      ScaffoldMessenger.maybeOf(context)?.showSnackBar(
        const SnackBar(
          content: Text(
            'Could not verify your two-step sign-in status. Check your '
            'connection and try again.',
          ),
        ),
      );
    }
    return false;
  }
  if (!context.mounted) return false;

  // OAuth-only accounts with no verified TOTP factor have neither a password nor
  // an authenticator code to re-confirm.
  if (!needsPassword && totpFactorIds.isEmpty) {
    return true;
  }

  final reauth = ref.read(reauthInProgressProvider.notifier);
  reauth.state = true;
  try {
    final confirmed = await showDialog<bool>(
      context: context,
      barrierDismissible: false,
      builder: (_) => ReauthDialog(
        email: email ?? '',
        requirePassword: needsPassword,
        title: needsPassword ? title : 'Confirm your authenticator code',
        reason: needsPassword
            ? reason
            : 'Enter the current code from your authenticator app to continue.',
        totpFactorIds: totpFactorIds,
        authRepository: ref.read(authRepositoryProvider),
        mfaRepository: mfa,
      ),
    );
    if (confirmed != true) return false;
    // Abort if MFA was required but the session is still AAL1 — never let callers proceed
    // believing step-up finished.
    if (mfa.challengeRequired) return false;
    return true;
  } finally {
    reauth.state = false;
  }
}

/// `app_metadata.providers` lists how the account can sign in; accounts created through an
/// identity provider only have no password to re-enter. Missing metadata counts as a password
/// account, the safer assumption.
bool _hasPassword(User user) {
  final providers = user.appMetadata['providers'];
  if (providers is List && providers.isNotEmpty) {
    return providers.contains('email');
  }
  final provider = user.appMetadata['provider'];
  return provider == null || provider == 'email';
}

/// Every verified authenticator, since the person may use any of them. The session user's own list
/// counts too when the loaded one is empty or cannot be loaded; throws when neither proves one.
Future<List<String>> _resolveVerifiedTotpFactorIds(
  User user,
  MfaRepository mfa,
) async {
  final known = [
    for (final factor in user.factors ?? const <Factor>[])
      if (factor.factorType == FactorType.totp &&
          factor.status == FactorStatus.verified)
        factor.id,
  ];
  try {
    final listed = [
      for (final factor in await mfa.listFactors())
        if (factor.verified) factor.id,
    ];
    return listed.isEmpty ? known : listed;
  } catch (_) {
    if (known.isEmpty) rethrow;
    return known;
  }
}

@visibleForTesting
class ReauthDialog extends StatefulWidget {
  const ReauthDialog({
    super.key,
    required this.email,
    required this.title,
    required this.reason,
    required this.totpFactorIds,
    required this.authRepository,
    required this.mfaRepository,
    this.requirePassword = true,
  });

  final String email;
  final bool requirePassword;
  final String title;
  final String reason;

  /// The account's verified authenticators, one of which must be re-answered. Empty without any.
  final List<String> totpFactorIds;
  final AuthRepository authRepository;
  final MfaRepository mfaRepository;

  @override
  State<ReauthDialog> createState() => _ReauthDialogState();
}

class _ReauthDialogState extends State<ReauthDialog> {
  final _password = TextEditingController();
  final _code = TextEditingController();
  bool _busy = false;
  bool _passwordConfirmed = false;
  String? _error;

  @override
  void dispose() {
    _password.dispose();
    _code.dispose();
    super.dispose();
  }

  Future<void> _submit() async {
    final needsPassword = widget.requirePassword;
    final needsCode = widget.totpFactorIds.isNotEmpty;
    if ((needsPassword && _password.text.isEmpty) ||
        (needsCode && _code.text.trim().isEmpty)) {
      setState(() => _error = 'Fill in every field.');
      return;
    }
    setState(() {
      _busy = true;
      _error = null;
    });
    if (needsPassword) {
      try {
        if (!_passwordConfirmed) {
          await widget.authRepository.signInWithPassword(
            email: widget.email,
            password: _password.text,
          );
          _passwordConfirmed = true;
        }
      } on AuthRetryableFetchException {
        _fail('Could not confirm your password. Check your connection.');
        return;
      } on AuthException {
        _fail("That password isn't correct.");
        return;
      } catch (_) {
        _fail('Could not confirm your password. Check your connection.');
        return;
      }
    }
    if (needsCode) {
      try {
        await challengeAnyFactor(
          widget.mfaRepository,
          factorIds: widget.totpFactorIds,
          code: _code.text.trim(),
        );
      } on AuthRetryableFetchException {
        _fail('Could not confirm your code. Check your connection.');
        return;
      } on AuthException {
        _fail("That code isn't correct.");
        return;
      } catch (_) {
        _fail('Could not confirm your code. Check your connection.');
        return;
      }
    }
    if (mounted) Navigator.of(context).pop(true);
  }

  void _fail(String message) {
    if (!mounted) return;
    setState(() {
      _busy = false;
      _error = message;
    });
  }

  @override
  Widget build(BuildContext context) {
    return AlertDialog(
      title: Text(widget.title),
      content: SingleChildScrollView(
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Text(widget.reason),
            const SizedBox(height: 12),
            if (widget.requirePassword) ...[
              TextField(
                controller: _password,
                obscureText: true,
                enabled: !_busy && !_passwordConfirmed,
                autofocus: true,
                autofillHints: const [AutofillHints.password],
                decoration:
                    const InputDecoration(labelText: 'Current password'),
                onSubmitted: (_) =>
                    widget.totpFactorIds.isEmpty ? _submit() : null,
              ),
              if (widget.totpFactorIds.isNotEmpty) const SizedBox(height: 12),
            ],
            if (widget.totpFactorIds.isNotEmpty) ...[
              TextField(
                controller: _code,
                enabled: !_busy,
                autofocus: !widget.requirePassword,
                keyboardType: TextInputType.number,
                maxLength: 6,
                decoration: const InputDecoration(
                  labelText: 'Authenticator code',
                  counterText: '',
                ),
                onSubmitted: (_) => _submit(),
              ),
            ],
            if (_error != null) ...[
              const SizedBox(height: 12),
              Text(
                _error!,
                style: TextStyle(color: Theme.of(context).colorScheme.error),
              ),
            ],
          ],
        ),
      ),
      actions: [
        TextButton(
          onPressed: _busy ? null : () => Navigator.of(context).pop(false),
          child: const Text('Cancel'),
        ),
        FilledButton(
          onPressed: _busy ? null : _submit,
          child: _busy
              ? const SizedBox(
                  width: 18,
                  height: 18,
                  child: CircularProgressIndicator(strokeWidth: 2),
                )
              : const Text('Confirm'),
        ),
      ],
    );
  }
}
