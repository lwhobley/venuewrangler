import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../core/auth/app_lock.dart';
import '../../core/auth/auth_providers.dart';
import '../../core/auth/reauth_dialog.dart';
import '../../core/auth/recovery_session.dart';
import '../../core/privacy/screen_security.dart';

/// How recent a sign-in must be to set a first app PIN without a password step-up.
const kAppPinFreshSignIn = Duration(minutes: 10);

/// True when this session was authenticated ([authenticatedAt], see
/// [sessionAuthenticatedAt]) within [kAppPinFreshSignIn] of [now]. Missing or future values
/// are not recent.
bool signedInRecently(DateTime? authenticatedAt, DateTime now) {
  if (authenticatedAt == null) return false;
  final age = now.toUtc().difference(authenticatedAt.toUtc());
  return !age.isNegative && age <= kAppPinFreshSignIn;
}

/// `/pin`: set, change or remove the app PIN on this device (see core/auth/app_lock.dart).
class PinSettingsScreen extends ConsumerStatefulWidget {
  const PinSettingsScreen({super.key});

  @override
  ConsumerState<PinSettingsScreen> createState() => _PinSettingsScreenState();
}

class _PinSettingsScreenState extends ConsumerState<PinSettingsScreen> {
  final _current = TextEditingController();
  final _pin = TextEditingController();
  final _confirm = TextEditingController();
  bool _busy = false;
  String? _error;

  @override
  void dispose() {
    _current.dispose();
    _pin.dispose();
    _confirm.dispose();
    super.dispose();
  }

  void _clearFields() {
    _current.clear();
    _pin.clear();
    _confirm.clear();
  }

  Future<bool> _checkCurrent() async {
    final ok =
        await ref.read(appLockProvider.notifier).verify(_current.text.trim());
    if (!ok && mounted) setState(() => _error = 'Current PIN is wrong.');
    return ok;
  }

  Future<void> _save({required bool replacing}) async {
    final userId = ref.read(currentUserIdProvider);
    if (userId == null) return;
    final pin = _pin.text.trim();
    final problem = appPinProblem(pin);
    if (problem != null) {
      setState(() => _error = problem);
      return;
    }
    if (pin != _confirm.text.trim()) {
      setState(() => _error = "The PINs don't match.");
      return;
    }
    // First-time set: require a step-up so an unlocked borrowed phone cannot lock the owner
    // out of the UI with a new PIN (M10). A sign-in within the last few minutes is that
    // step-up already; this is the only route for staff who sign in with their staff login
    // PIN and do not know their account password.
    if (!replacing) {
      final session = ref.read(authRepositoryProvider).currentSession;
      if (!signedInRecently(sessionAuthenticatedAt(session), DateTime.now())) {
        final steppedUp = await confirmPasswordReauth(
          context,
          ref,
          title: 'Confirm your password',
          reason: 'Enter your current password before setting an app PIN. '
              'If you sign in with a staff PIN, sign out and back in, then set it '
              'within ${kAppPinFreshSignIn.inMinutes} minutes.',
        );
        if (!steppedUp || !mounted) return;
      }
    }
    setState(() {
      _busy = true;
      _error = null;
    });
    try {
      if (replacing && !await _checkCurrent()) return;
      await ref.read(appLockProvider.notifier).setPin(userId: userId, pin: pin);
      if (!mounted) return;
      _clearFields();
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(content: Text(replacing ? 'PIN changed.' : 'PIN set.')),
      );
    } catch (_) {
      if (mounted) setState(() => _error = 'Could not save the PIN.');
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  Future<void> _remove() async {
    setState(() {
      _busy = true;
      _error = null;
    });
    try {
      if (!await _checkCurrent()) return;
      await ref.read(appLockProvider.notifier).removePin();
      if (!mounted) return;
      _clearFields();
      ScaffoldMessenger.of(context).showSnackBar(
        const SnackBar(content: Text('PIN removed.')),
      );
    } catch (_) {
      if (mounted) setState(() => _error = 'Could not remove the PIN.');
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  Widget _pinField(TextEditingController controller, String label, Key key) =>
      TextField(
        key: key,
        controller: controller,
        enabled: !_busy,
        obscureText: true,
        keyboardType: TextInputType.number,
        inputFormatters: [
          FilteringTextInputFormatter.digitsOnly,
          LengthLimitingTextInputFormatter(6),
        ],
        decoration: InputDecoration(labelText: label),
      );

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final hasPin = ref.watch(appLockProvider.select((s) => s.hasPin));
    return SecureScreen(
      child: Scaffold(
        appBar: AppBar(title: const Text('App PIN')),
        body: !appLockSupported
            ? const Center(
                child: Text('App PIN is only available in the mobile app.'),
              )
            : ListView(
                padding: const EdgeInsets.all(24),
                children: [
                  Text(
                    hasPin
                        ? 'Your PIN unlocks the app on this phone after it has been away '
                            'for ${kAppLockTimeout.inMinutes} minutes or restarted.'
                        : 'Set a 4–6 digit PIN to unlock the app on this phone instead of '
                            'staying open. It is only stored on this device; signing out removes it.',
                    style: theme.textTheme.bodyMedium,
                  ),
                  const SizedBox(height: 16),
                  if (hasPin) ...[
                    _pinField(
                      _current,
                      'Current PIN',
                      const Key('pin-current'),
                    ),
                    const SizedBox(height: 12),
                  ],
                  _pinField(
                    _pin,
                    hasPin ? 'New PIN' : 'PIN',
                    const Key('pin-new'),
                  ),
                  const SizedBox(height: 12),
                  _pinField(_confirm, 'Confirm PIN', const Key('pin-confirm')),
                  if (_error != null) ...[
                    const SizedBox(height: 12),
                    Text(
                      _error!,
                      style: TextStyle(color: theme.colorScheme.error),
                    ),
                  ],
                  const SizedBox(height: 16),
                  FilledButton(
                    onPressed: _busy ? null : () => _save(replacing: hasPin),
                    child: _busy
                        ? const SizedBox(
                            width: 20,
                            height: 20,
                            child: CircularProgressIndicator(strokeWidth: 2),
                          )
                        : Text(hasPin ? 'Change PIN' : 'Set PIN'),
                  ),
                  if (hasPin) ...[
                    const SizedBox(height: 8),
                    TextButton(
                      onPressed: _busy ? null : _remove,
                      child: const Text('Remove PIN (enter current PIN above)'),
                    ),
                  ],
                ],
              ),
      ),
    );
  }
}
