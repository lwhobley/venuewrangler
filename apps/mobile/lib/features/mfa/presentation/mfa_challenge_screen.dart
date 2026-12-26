import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../../core/auth/auth_providers.dart';
import '../../../core/auth/auth_repository.dart';
import '../../../core/auth/sign_out_service.dart';
import '../domain/mfa_error.dart';

/// Second step of sign-in: the session passed the password (AAL1) but the account has an
/// authenticator, so the router (app/router.dart) holds the user here until a valid code
/// upgrades the session to AAL2. Leaving the screen is only possible by signing out.
class MfaChallengeScreen extends ConsumerStatefulWidget {
  const MfaChallengeScreen({super.key});

  @override
  ConsumerState<MfaChallengeScreen> createState() => _MfaChallengeScreenState();
}

class _MfaChallengeScreenState extends ConsumerState<MfaChallengeScreen> {
  final _code = TextEditingController();
  bool _busy = false;
  String? _error;
  late Future<List<String>> _factors = _loadFactors();

  /// The person's working authenticators: a code from any of them is accepted.
  Future<List<String>> _loadFactors() async => [
        for (final factor
            in await ref.read(mfaRepositoryProvider).listFactors())
          if (factor.verified) factor.id,
      ];

  void _retry() {
    // A password-recovery session is also held here when its factor check failed (see
    // probeRecoveryMfaHold); re-running it releases an account that has no authenticator.
    unawaited(
      probeRecoveryMfaHold(
        ProviderScope.containerOf(context, listen: false).read,
      ),
    );
    setState(() {
      _factors = _loadFactors();
    });
  }

  @override
  void dispose() {
    _code.dispose();
    super.dispose();
  }

  Future<void> _submit(List<String> factorIds) async {
    final code = _code.text.trim();
    if (code.length != 6) {
      setState(() => _error = 'Enter the 6-digit code from your app.');
      return;
    }
    setState(() {
      _busy = true;
      _error = null;
    });
    try {
      // On success Supabase emits mfaChallengeVerified; the router then leaves this screen.
      await challengeAnyFactor(
        ref.read(mfaRepositoryProvider),
        factorIds: factorIds,
        code: code,
      );
    } catch (error) {
      if (mounted) setState(() => _error = mfaErrorMessage(error));
      _code.clear();
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    return Scaffold(
      appBar: AppBar(
        title: const Text('Two-factor authentication'),
        automaticallyImplyLeading: false,
        actions: [
          IconButton(
            icon: const Icon(Icons.logout),
            tooltip: 'Sign out',
            onPressed: () => confirmAndSignOut(context),
          ),
        ],
      ),
      body: FutureBuilder<List<String>>(
        future: _factors,
        builder: (context, snapshot) {
          if (snapshot.connectionState != ConnectionState.done) {
            return const Center(child: CircularProgressIndicator());
          }
          final factorIds = snapshot.data ?? const <String>[];
          if (snapshot.hasError || factorIds.isEmpty) {
            return Center(
              child: Padding(
                padding: const EdgeInsets.all(24),
                child: Column(
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    Text(
                      'Could not load your authenticator. Try again, or sign '
                      'out and back in.',
                      textAlign: TextAlign.center,
                      style: theme.textTheme.bodyLarge,
                    ),
                    const SizedBox(height: 16),
                    FilledButton(
                      onPressed: _retry,
                      child: const Text('Try again'),
                    ),
                  ],
                ),
              ),
            );
          }
          return Center(
            child: SingleChildScrollView(
              padding: const EdgeInsets.all(24),
              child: ConstrainedBox(
                constraints: const BoxConstraints(maxWidth: 420),
                child: Column(
                  mainAxisSize: MainAxisSize.min,
                  crossAxisAlignment: CrossAxisAlignment.stretch,
                  children: [
                    Icon(
                      Icons.shield_outlined,
                      size: 48,
                      color: theme.colorScheme.primary,
                    ),
                    const SizedBox(height: 16),
                    Text(
                      'Enter the 6-digit code from your authenticator app.',
                      textAlign: TextAlign.center,
                      style: theme.textTheme.bodyLarge,
                    ),
                    const SizedBox(height: 16),
                    TextField(
                      controller: _code,
                      autofocus: true,
                      enabled: !_busy,
                      keyboardType: TextInputType.number,
                      maxLength: 6,
                      textAlign: TextAlign.center,
                      autofillHints: const [AutofillHints.oneTimeCode],
                      style: theme.textTheme.headlineSmall,
                      decoration: const InputDecoration(
                        labelText: 'Authenticator code',
                        counterText: '',
                      ),
                      onSubmitted: (_) => _submit(factorIds),
                    ),
                    if (_error != null) ...[
                      const SizedBox(height: 12),
                      Text(
                        _error!,
                        textAlign: TextAlign.center,
                        style: TextStyle(color: theme.colorScheme.error),
                      ),
                    ],
                    const SizedBox(height: 16),
                    FilledButton(
                      onPressed: _busy ? null : () => _submit(factorIds),
                      child: _busy
                          ? const SizedBox(
                              width: 20,
                              height: 20,
                              child: CircularProgressIndicator(strokeWidth: 2),
                            )
                          : const Text('Verify'),
                    ),
                  ],
                ),
              ),
            ),
          );
        },
      ),
    );
  }
}
