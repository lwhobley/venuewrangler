import 'dart:async';

import 'package:connectivity_plus/connectivity_plus.dart';
import 'package:flutter/widgets.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../auth/auth_providers.dart';
import 'offline_queue_providers.dart';

/// Connectivity changes; overridable in tests (the real stream needs a platform channel).
final connectivityChangesProvider = Provider<Stream<List<ConnectivityResult>>>(
  (ref) => Connectivity().onConnectivityChanged,
);

/// While the signed-in user has queued writes, the queue is retried after this long, then
/// after twice as long each time up to [kOfflineQueueMaxRetryDelay].
const Duration kOfflineQueueFirstRetryDelay = Duration(seconds: 10);
const Duration kOfflineQueueMaxRetryDelay = Duration(minutes: 5);

/// Watching this provider anywhere (app/app.dart does, once, app-wide) activates listeners
/// that flush the offline queue on startup, whenever connectivity is regained, whenever a
/// user signs in, and whenever the app returns to the foreground. It has no state of its own —
/// it exists purely for its side effect — so nothing else should depend on its value.
final offlineQueueConnectivityProvider = Provider<void>((ref) {
  final controller = ref.read(offlineQueueControllerProvider.notifier);

  // Also attempt a flush on startup, in case mutations were queued during a previous session
  // that ended while still offline.
  controller.flush(onlyUserId: ref.read(currentUserIdProvider));

  // A write queued after a timeout or a 5xx on a steady connection sees no connectivity
  // change, so it would otherwise wait for the next app start. One timer at a time: it is
  // (re)armed while this user has pending writes, or the stored queue could not be read or
  // saved, and dropped as soon as neither holds.
  Timer? retryTimer;
  var retryDelay = kOfflineQueueFirstRetryDelay;
  var disposed = false;
  void syncRetryTimer() {
    final userId = ref.read(currentUserIdProvider);
    final queue = ref.read(offlineQueueControllerProvider);
    final needsRetry = userId != null &&
        (queue.storeBehind || queue.pending.any((m) => m.userId == userId));
    if (!needsRetry) {
      retryTimer?.cancel();
      retryTimer = null;
      retryDelay = kOfflineQueueFirstRetryDelay;
      return;
    }
    if (retryTimer != null) return;
    retryTimer = Timer(retryDelay, () {
      retryTimer = null;
      retryDelay = retryDelay * 2 < kOfflineQueueMaxRetryDelay
          ? retryDelay * 2
          : kOfflineQueueMaxRetryDelay;
      controller
          .flush(onlyUserId: ref.read(currentUserIdProvider))
          .whenComplete(() {
        if (!disposed) syncRetryTimer();
      });
    });
  }

  ref.listen(
    offlineQueueControllerProvider,
    (_, __) => syncRetryTimer(),
    fireImmediately: true,
  );

  // A cold start while signed out flushes nothing (no owner). Signing in while already online
  // never fires a connectivity change either, so flush that user's queued writes now rather
  // than waiting for the next network flip (review E11).
  ref.listen<String?>(currentUserIdProvider, (previous, next) {
    if (next != null && next != previous) controller.flush(onlyUserId: next);
    syncRetryTimer();
  });

  final subscription = ref.watch(connectivityChangesProvider).listen((results) {
    final hasConnection =
        results.any((result) => result != ConnectivityResult.none);
    if (hasConnection) {
      controller.flush(onlyUserId: ref.read(currentUserIdProvider));
    }
  });

  final lifecycle = AppLifecycleListener(
    onResume: () =>
        controller.flush(onlyUserId: ref.read(currentUserIdProvider)),
  );

  ref.onDispose(() {
    disposed = true;
    retryTimer?.cancel();
    subscription.cancel();
    lifecycle.dispose();
  });
});
