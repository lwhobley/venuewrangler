import 'dart:async';

import 'package:file_picker/file_picker.dart';
import 'package:flutter/material.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:supabase_flutter/supabase_flutter.dart';

import '../network/supabase_providers.dart';
import '../offline/offline_queue_providers.dart';
import '../storage/secure_session_storage.dart';
import '../../features/notifications/application/notifications_providers.dart';
import 'auth_providers.dart';

/// Deletes the temporary copies `file_picker` made of documents/imports the person chose
/// (they are otherwise left in the app cache until the OS reclaims it). Unsupported on web and
/// desktop; callers must treat a failure as non-fatal.
Future<void> clearPickerTemporaryFiles() async {
  if (kIsWeb) return;
  await FilePicker.platform.clearTemporaryFiles();
}

/// Overridable in tests; the real implementation touches a platform channel.
final pickerTemporaryFilesCleanerProvider =
    Provider<Future<void> Function()>((ref) => clearPickerTemporaryFiles);

/// Remembers who was last signed in and whether the sign-out cleanup has already run for that
/// session, so the UI sign-out path and the global `signedOut` listener (below) never both run
/// it. Lives for the app's lifetime in the root container.
class SignOutCleanupGate {
  String? lastUserId;
  bool _done = false;
  Future<void>? _running;

  /// Whether the person chose to sign out, so whatever they have not sent goes too.
  bool discardUnsent = false;

  /// A session exists: remember its owner and re-arm the cleanup for its eventual sign-out.
  void sessionStarted(String userId) {
    lastUserId = userId;
    _done = false;
    discardUnsent = false;
  }

  /// Runs [body] unless the cleanup for this session already ran (or is running, in which case
  /// this waits for that run to finish).
  Future<void> runOnce(Future<void> Function() body) {
    if (_done) return Future<void>.value();
    return _running ??= body().whenComplete(() {
      _done = true;
      _running = null;
    });
  }

  /// A sign-out attempt failed after the cleanup ran and the session is still alive.
  void reset() => _done = false;
}

final signOutCleanupGateProvider =
    Provider<SignOutCleanupGate>((ref) => SignOutCleanupGate());

/// Everything that must happen when a session ends, whoever ended it: push-token revocation
/// (queued for the next sign-in when offline or unauthenticated), picker temp files and the
/// secure-storage wipe. When the person chose to sign out ([SignOutCleanupGate.discardUnsent])
/// their unsent changes and floor-plan drafts go too. When the server ended the session they
/// did not choose that, so both stay, encrypted and marked with their owner, for the next time
/// they sign in here.
///
/// Each step is isolated: a failure in one never prevents the others. Idempotent per session via
/// [SignOutCleanupGate]. [userId] is the account that is signing out; when the session is
/// already gone (server-initiated sign-out) the caller must supply it from the gate.
Future<void> runSignOutCleanup(
  ProviderContainer container, {
  String? userId,
}) {
  final gate = container.read(signOutCleanupGateProvider);
  final owner = userId ?? gate.lastUserId;
  return gate.runOnce(() => _cleanup(container, owner));
}

/// Stops push registration and revokes this device's push token server-side. The revoke RPCs
/// are granted only to `authenticated`, so this must run while the session is still alive; a
/// UI sign-out calls it before `signOut()`. On success the stored token is forgotten so the
/// post-sign-out cleanup does not retry unauthenticated. On failure (offline, or the session
/// is already gone) the token is kept as a pending revocation for the next signed-in session.
Future<void> _revokePushToken(ProviderContainer container) async {
  const storage = SecureSessionStorage();
  try {
    await container.read(pushRegistrationServiceProvider).dispose();
    final token = await storage.read(registeredPushTokenStorageKey);
    if (token != null) {
      try {
        await container
            .read(notificationsRepositoryProvider)
            .unregisterPushToken(
              token,
              revocationSecret:
                  await storage.read(pushInstallationSecretStorageKey),
            );
        await storage.delete(pendingPushTokenRevocationStorageKey);
        await storage.delete(registeredPushTokenStorageKey);
      } catch (_) {
        // Preserve the device token across secure-session cleanup so the next signed-in
        // session can revoke it before registering this device for another account.
        await storage.write(pendingPushTokenRevocationStorageKey, token);
      }
    }
  } catch (error) {
    // Network failure must not trap a person in the previous account.
    debugPrint('Sign-out: push token revocation skipped: $error');
  }
}

Future<void> _cleanup(ProviderContainer container, String? userId) async {
  const storage = SecureSessionStorage();
  // A UI sign-out already revoked the token while signed in; this covers server-initiated
  // sign-outs, where it can only queue the token for the next session.
  await _revokePushToken(container);
  final discard = container.read(signOutCleanupGateProvider).discardUnsent;
  if (discard) {
    try {
      await container
          .read(offlineQueueControllerProvider.notifier)
          .clearAll(forUserId: userId);
    } catch (error) {
      // Queue clear must never block sign-out.
      debugPrint('Sign-out: offline queue clear failed: $error');
    }
  }
  try {
    // On iOS this empties the whole temporary folder, where photos that are still waiting to be
    // sent are kept too.
    final queue = container.read(offlineQueueControllerProvider);
    if (defaultTargetPlatform != TargetPlatform.iOS ||
        (queue.pending.isEmpty &&
            queue.conflicts.isEmpty &&
            !queue.storeBehind)) {
      await container.read(pickerTemporaryFilesCleanerProvider)();
    }
  } catch (error) {
    debugPrint('Sign-out: picker temp files not cleared: $error');
  }
  try {
    await storage.clearAll(signingOutUserId: discard ? userId : null);
  } catch (error) {
    // Secure-storage clear must never block sign-out.
    debugPrint('Sign-out: secure storage clear failed: $error');
  }
}

/// Single sign-out path every screen must use: revokes this device's push token while still
/// signed in, ends the auth session, then clears the per-user offline queue and secure
/// session values. Signing out before the wipe means a
/// failed `signOut()` leaves local data intact so the person can keep working offline and
/// retry. Flush already filters by the current user, so a brief window after a successful
/// remote sign-out (before local prune finishes) cannot replay another account's writes.
///
/// Takes a [ProviderContainer] rather than a widget ref, so a caller that awaits something
/// first (and may be unmounted when it resumes) can capture the container before the await.
/// Each cleanup step is isolated: a failure in one never prevents the others.
///
/// Queued offline writes get one last chance to sync first, for at most [flushTimeout]. What is
/// still unsent is then discarded, unless [discardUnsent] is false because something other than
/// the person is ending the session. Sign-out buttons use [confirmAndSignOut], which asks.
Future<void> signOutAndClearScopedData(
  ProviderContainer container, {
  Duration flushTimeout = const Duration(seconds: 5),
  bool discardUnsent = true,
}) async {
  String? userId;
  try {
    userId = container.read(currentUserIdProvider);
  } catch (_) {
    // No auth wiring (some tests): the cleanup then has no owner to prune.
  }
  try {
    await container
        .read(offlineQueueControllerProvider.notifier)
        .flush(onlyUserId: userId)
        .timeout(flushTimeout);
  } catch (_) {
    // Best effort: offline, slow, or failing, the sign-out goes ahead.
  }
  // Revoke while the session can still authorize the RPC; after signOut() it would fail and
  // the previous account's notifications would keep reaching this device.
  await _revokePushToken(container);
  final auth = container.read(authRepositoryProvider);
  // Set before signing out: the signed-out event starts the cleanup on its own.
  final gate = container.read(signOutCleanupGateProvider);
  gate.discardUnsent = discardUnsent;
  try {
    await auth.signOut();
  } catch (_) {
    // The auth client drops the local session before it calls the server, so an unreachable
    // server still leaves the person signed out here: finish the cleanup. Only when a session
    // is really still alive is the queue and secure storage left untouched; rebuild the push
    // registration service since _revokePushToken disposed the old instance.
    if (auth.currentSession != null) {
      gate.discardUnsent = false;
      container.invalidate(pushRegistrationServiceProvider);
      rethrow;
    }
  }
  await runSignOutCleanup(container, userId: userId);
}

/// What a sign-out button does: sends what is waiting, asks first if some of it could not be
/// sent, then [signOutAndClearScopedData].
Future<void> confirmAndSignOut(
  BuildContext context, {
  Duration flushTimeout = const Duration(seconds: 5),
}) async {
  final container = ProviderScope.containerOf(context, listen: false);
  final userId = container.read(currentUserIdProvider);
  var unsent = 0;
  var draft = false;
  try {
    final queue = container.read(offlineQueueControllerProvider.notifier);
    unsent = await queue.unsentCount(userId).timeout(flushTimeout);
    if (unsent > 0) {
      try {
        await queue.flush(onlyUserId: userId).timeout(flushTimeout);
      } catch (_) {
        // Offline or slow: the count below says what is left.
      }
      unsent = await queue.unsentCount(userId).timeout(flushTimeout);
    }
  } catch (error) {
    debugPrint('Sign-out: unsent changes could not be counted: $error');
    final known =
        container.read(offlineQueueControllerProvider).forUser(userId);
    unsent = known.pending.length + known.conflicts.length;
  }
  try {
    draft = userId != null &&
        await const SecureSessionStorage().hasFloorDraft(userId);
  } catch (error) {
    debugPrint('Sign-out: floor-plan drafts could not be checked: $error');
  }
  if (unsent > 0 || draft) {
    if (!context.mounted) return;
    final discard = await showDialog<bool>(
      context: context,
      builder: (context) => AlertDialog(
        title: Text(
          switch (unsent) {
            0 => "Your floor plan changes aren't published",
            1 => "1 change hasn't been sent",
            _ => "$unsent changes haven't been sent",
          },
        ),
        content: Text(
          [
            if (unsent > 0)
              'What was not sent is saved on this device only, and signing out deletes it. To '
                  'keep it, stay signed in and open the app when you have a connection.',
            if (draft)
              'Floor plan changes you have not published are deleted too. To keep them, stay '
                  'signed in and publish them first.',
          ].join('\n\n'),
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(context, true),
            child: const Text('Sign out and delete'),
          ),
          FilledButton(
            onPressed: () => Navigator.pop(context, false),
            child: const Text('Stay signed in'),
          ),
        ],
      ),
    );
    if (discard != true) return;
  }
  await signOutAndClearScopedData(container, flushTimeout: flushTimeout);
}

/// Side-effect only, watched once at the app root (app/app.dart): runs [runSignOutCleanup] when
/// Supabase ends the session on its own (refresh token revoked or reused, account removed,
/// session timebox or inactivity timeout), which never passes through a sign-out button.
/// A UI sign-out has already run the cleanup by then, so it is skipped.
final serverSignOutCleanupProvider = Provider<void>((ref) {
  final gate = ref.read(signOutCleanupGateProvider);
  try {
    final existing = ref.read(authRepositoryProvider).currentSession;
    if (existing != null) gate.sessionStarted(existing.user.id);
  } catch (_) {
    // Auth not available (tests): the first auth event seeds the gate instead.
  }
  ref.listen<AsyncValue<AuthState>>(authStateChangesProvider, (_, next) {
    final state = next.valueOrNull;
    if (state == null) return;
    switch (state.event) {
      case AuthChangeEvent.signedOut:
        unawaited(runSignOutCleanup(ref.container));
      case AuthChangeEvent.signedIn || AuthChangeEvent.initialSession:
        final user = state.session?.user;
        if (user != null) gate.sessionStarted(user.id);
      default:
        // Token refreshes etc. carry the same session; keep the owner current.
        final user = state.session?.user;
        if (user != null) gate.lastUserId = user.id;
    }
  });
});
