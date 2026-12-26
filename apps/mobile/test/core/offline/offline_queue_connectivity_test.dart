import 'dart:async';

import 'package:connectivity_plus/connectivity_plus.dart';
import 'package:flutter/widgets.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:venuewrangler_mobile/core/auth/auth_providers.dart';
import 'package:venuewrangler_mobile/core/offline/offline_queue_connectivity.dart';
import 'package:venuewrangler_mobile/core/offline/offline_queue_controller.dart';
import 'package:venuewrangler_mobile/core/offline/offline_queue_providers.dart';
import 'package:venuewrangler_mobile/core/offline/offline_queue_store.dart';
import 'package:venuewrangler_mobile/core/offline/pending_mutation.dart';

class _Store implements OfflineQueueStore {
  List<PendingMutation> saved = const [];
  bool failing = false;

  @override
  Future<List<PendingMutation>> loadAll() async =>
      failing ? throw StateError('storage is locked') : saved;

  @override
  Future<void> saveAll(List<PendingMutation> mutations) async {
    if (failing) throw StateError('storage is locked');
    saved = mutations;
  }
}

class _RecordingController extends OfflineQueueController {
  _RecordingController() : super(_Store(), const {});

  final flushes = <String?>[];

  @override
  Future<void> flush({String? onlyUserId}) async => flushes.add(onlyUserId);
}

void main() {
  test('flushes on startup, on sign-in and when connectivity returns (E11)',
      () async {
    final controller = _RecordingController();
    final connectivity = StreamController<List<ConnectivityResult>>();
    final userId = StateProvider<String?>((ref) => null);
    final container = ProviderContainer(
      overrides: [
        offlineQueueControllerProvider.overrideWith((ref) => controller),
        currentUserIdProvider.overrideWith((ref) => ref.watch(userId)),
        connectivityChangesProvider.overrideWithValue(connectivity.stream),
      ],
    );
    addTearDown(() {
      container.dispose();
      connectivity.close();
    });

    container.read(offlineQueueConnectivityProvider);
    expect(controller.flushes, [null], reason: 'startup, signed out');

    // Signing in while already online: no connectivity event, still flushes.
    container.read(userId.notifier).state = 'user-1';
    await Future<void>.delayed(Duration.zero);
    expect(controller.flushes, [null, 'user-1']);

    connectivity.add([ConnectivityResult.none]);
    await Future<void>.delayed(Duration.zero);
    expect(controller.flushes, [null, 'user-1'], reason: 'still offline');

    connectivity.add([ConnectivityResult.wifi]);
    await Future<void>.delayed(Duration.zero);
    expect(controller.flushes, [null, 'user-1', 'user-1']);

    // Signing out does not flush (nothing to flush for nobody).
    container.read(userId.notifier).state = null;
    await Future<void>.delayed(Duration.zero);
    expect(controller.flushes, [null, 'user-1', 'user-1']);
  });

  /// Starts the provider as user-1 with nothing queued.
  (ProviderContainer, _RecordingController) start() {
    final controller = _RecordingController();
    final container = ProviderContainer(
      overrides: [
        offlineQueueControllerProvider.overrideWith((ref) => controller),
        currentUserIdProvider.overrideWith((ref) => 'user-1'),
        connectivityChangesProvider.overrideWithValue(const Stream.empty()),
      ],
    );
    container.read(offlineQueueConnectivityProvider);
    controller.flushes.clear();
    return (container, controller);
  }

  // testWidgets for its fake clock: tester.pump(duration) is what makes the retry timer fire.
  group('retry while writes are pending', () {
    PendingMutation queued(String id, String userId) => PendingMutation(
          id: id,
          kind: 'test_kind',
          payload: const {},
          createdAt: DateTime(2026),
          userId: userId,
        );

    testWidgets('a queued write is retried without any connectivity change',
        (tester) async {
      final (container, controller) = start();

      await tester.pump(const Duration(hours: 1));
      expect(controller.flushes, isEmpty, reason: 'nothing queued');

      await controller.enqueue(queued('m1', 'user-1'));
      await tester.pump(
        kOfflineQueueFirstRetryDelay - const Duration(seconds: 1),
      );
      expect(controller.flushes, isEmpty);
      await tester.pump(const Duration(seconds: 1));
      expect(controller.flushes, ['user-1']);

      container.dispose();
    });

    testWidgets('the wait doubles after each try, up to the cap',
        (tester) async {
      final (container, controller) = start();
      await controller.enqueue(queued('m1', 'user-1'));

      var wait = kOfflineQueueFirstRetryDelay;
      for (var tries = 0; tries < 8; tries++) {
        await tester.pump(wait - const Duration(seconds: 1));
        expect(controller.flushes, hasLength(tries), reason: 'before $wait');
        await tester.pump(const Duration(seconds: 1));
        expect(controller.flushes, hasLength(tries + 1), reason: 'at $wait');
        wait = wait * 2 < kOfflineQueueMaxRetryDelay
            ? wait * 2
            : kOfflineQueueMaxRetryDelay;
      }
      expect(wait, kOfflineQueueMaxRetryDelay, reason: 'the cap was reached');

      container.dispose();
    });

    testWidgets('stops once nothing is pending, and starts short again',
        (tester) async {
      final (container, controller) = start();
      await controller.enqueue(queued('m1', 'user-1'));
      for (var i = 0; i < 10; i++) {
        await tester.pump(kOfflineQueueMaxRetryDelay);
      }

      await controller.dismissConflict('m1');
      final tries = controller.flushes.length;
      await tester.pump(const Duration(hours: 1));
      expect(controller.flushes, hasLength(tries));

      await controller.enqueue(queued('m2', 'user-1'));
      await tester.pump(kOfflineQueueFirstRetryDelay);
      expect(controller.flushes, hasLength(tries + 1));

      container.dispose();
    });

    testWidgets("another user's queued write does not start retries",
        (tester) async {
      final (container, controller) = start();
      await controller.enqueue(queued('theirs', 'user-2'));

      await tester.pump(const Duration(hours: 1));
      expect(controller.flushes, isEmpty);

      container.dispose();
    });

    testWidgets('storage that failed is tried again with nothing pending',
        (tester) async {
      for (final atLaunch in [true, false]) {
        final store = _Store()
          ..saved = [
            if (atLaunch)
              queued('m1', 'user-1')
            else
              queued('m1', 'user-1').withConflict('changed'),
          ]
          ..failing = atLaunch;
        final container = ProviderContainer(
          overrides: [
            offlineQueueStoreProvider.overrideWithValue(store),
            offlineQueueHandlersProvider.overrideWithValue({
              'test_kind': (_) async =>
                  const MutationResult(MutationOutcome.applied),
            }),
            currentUserIdProvider.overrideWith((ref) => 'user-1'),
            connectivityChangesProvider.overrideWithValue(const Stream.empty()),
          ],
        );
        container.read(offlineQueueConnectivityProvider);
        await tester.pump(const Duration(milliseconds: 10));
        if (!atLaunch) {
          store.failing = true;
          await container
              .read(offlineQueueControllerProvider.notifier)
              .dismissConflict('m1');
        }
        expect(store.saved, hasLength(1));

        store.failing = false;
        await tester.pump(kOfflineQueueFirstRetryDelay * 2);
        await tester.pump(const Duration(milliseconds: 10));
        expect(store.saved, isEmpty, reason: 'at launch: $atLaunch');
        container.dispose();
      }
    });

    testWidgets('disposing the provider cancels the retry', (tester) async {
      final (container, controller) = start();
      await controller.enqueue(queued('m1', 'user-1'));

      container.dispose();
      await tester.pump(const Duration(hours: 1));
      expect(controller.flushes, isEmpty);
    });
  });

  test('flushes when the app returns to the foreground', () {
    final (container, controller) = start();
    addTearDown(container.dispose);

    final binding = TestWidgetsFlutterBinding.instance;
    binding.handleAppLifecycleStateChanged(AppLifecycleState.inactive);
    expect(controller.flushes, isEmpty);
    binding.handleAppLifecycleStateChanged(AppLifecycleState.resumed);
    expect(controller.flushes, ['user-1']);
  });
}
