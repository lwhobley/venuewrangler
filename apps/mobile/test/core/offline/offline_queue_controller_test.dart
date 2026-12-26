import 'dart:async';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:venuewrangler_mobile/core/offline/offline_queue_controller.dart';
import 'package:venuewrangler_mobile/core/offline/offline_queue_store.dart';
import 'package:venuewrangler_mobile/core/offline/pending_mutation.dart';

class _SlowStore implements OfflineQueueStore {
  _SlowStore(this.inner);

  final OfflineQueueStore inner;

  Future<void> _pause() => Future.delayed(const Duration(milliseconds: 2));

  @override
  Future<List<PendingMutation>?> loadAll() async {
    final entries = await inner.loadAll();
    await _pause();
    return entries;
  }

  @override
  Future<void> saveAll(List<PendingMutation> mutations) async {
    await _pause();
    await inner.saveAll(mutations);
  }
}

class _InMemoryOfflineQueueStore implements OfflineQueueStore {
  List<PendingMutation> saved = const [];
  bool failReads = false, failWrites = false, damaged = false;

  /// What a read or save waits for before it finishes.
  Completer<void>? readGate, writeGate;

  @override
  Future<List<PendingMutation>?> loadAll() async {
    if (failReads) throw StateError('storage is locked');
    final entries = damaged ? null : saved;
    await readGate?.future;
    return entries;
  }

  @override
  Future<void> saveAll(List<PendingMutation> mutations) async {
    await writeGate?.future;
    if (failWrites) throw StateError('storage is full');
    damaged = false;
    saved = mutations;
  }
}

/// The first save takes noticeably longer than later ones, so two un-serialized overlapping
/// writes would complete out of order.
class _SlowFirstWriteStore implements OfflineQueueStore {
  List<PendingMutation> saved = const [];
  int _calls = 0;

  @override
  Future<List<PendingMutation>> loadAll() async => saved;

  @override
  Future<void> saveAll(List<PendingMutation> mutations) async {
    final call = ++_calls;
    if (call == 1) await Future<void>.delayed(const Duration(milliseconds: 40));
    saved = mutations;
  }
}

PendingMutation _mutation({
  String id = 'm1',
  String kind = 'test_kind',
  int attempts = 0,
}) {
  return PendingMutation(
    id: id,
    kind: kind,
    payload: const {'value': 1},
    createdAt: DateTime(2026),
    attemptCount: attempts,
  );
}

void main() {
  group('OfflineQueueController', () {
    test('enqueue adds to pending and persists to the store', () async {
      final store = _InMemoryOfflineQueueStore();
      final controller = OfflineQueueController(store, const {});
      await controller.ready;

      await controller.enqueue(_mutation());

      expect(controller.state.pending, hasLength(1));
      expect(store.saved, hasLength(1));
    });

    test('flush removes a mutation whose handler reports applied', () async {
      final store = _InMemoryOfflineQueueStore();
      final controller = OfflineQueueController(store, {
        'test_kind': (payload) async =>
            const MutationResult(MutationOutcome.applied),
      });
      await controller.ready;
      await controller.enqueue(_mutation());

      await controller.flush();

      expect(controller.state.pending, isEmpty);
      expect(controller.state.conflicts, isEmpty);
    });

    test(
        'flush moves a mutation whose handler reports a conflict out of pending, and never '
        'retries it again', () async {
      var callCount = 0;
      final store = _InMemoryOfflineQueueStore();
      final controller = OfflineQueueController(store, {
        'test_kind': (payload) async {
          callCount++;
          return const MutationResult(
            MutationOutcome.conflict,
            message: 'changed elsewhere',
          );
        },
      });
      await controller.ready;
      await controller.enqueue(_mutation());

      await controller.flush();
      await controller.flush();

      expect(controller.state.pending, isEmpty);
      expect(controller.state.conflicts, hasLength(1));
      expect(
        callCount,
        1,
        reason: 'a conflicted mutation must not be retried on a later flush',
      );
    });

    test(
        'flush keeps a retryable failure pending and increments its attempt count',
        () async {
      final store = _InMemoryOfflineQueueStore();
      final controller = OfflineQueueController(store, {
        'test_kind': (payload) async =>
            const MutationResult(MutationOutcome.retryableFailure),
      });
      await controller.ready;
      await controller.enqueue(_mutation());

      await controller.flush();

      expect(controller.state.pending, hasLength(1));
      expect(controller.state.pending.single.attemptCount, 1);
      expect(controller.state.conflicts, isEmpty);
    });

    test(
        'a retryable failure becomes a conflict once it reaches kMaxMutationAttempts',
        () async {
      final store = _InMemoryOfflineQueueStore();
      final controller = OfflineQueueController(store, {
        'test_kind': (payload) async =>
            const MutationResult(MutationOutcome.retryableFailure),
      });
      await controller.ready;
      await controller.enqueue(_mutation(attempts: kMaxMutationAttempts - 1));

      await controller.flush();

      // Moved out of pending, not duplicated into both lists.
      expect(controller.state.pending, isEmpty);
      expect(controller.state.conflicts, hasLength(1));
      expect(store.saved, hasLength(1));
    });

    test('conflicts are persisted and restored after a restart', () async {
      final store = _InMemoryOfflineQueueStore();
      final first = OfflineQueueController(store, {
        'test_kind': (payload) async =>
            const MutationResult(MutationOutcome.conflict),
      });
      await first.ready;
      await first.enqueue(_mutation(id: 'conflicted'));
      await first.flush();
      expect(first.state.conflicts, hasLength(1));

      final restarted = OfflineQueueController(store, const {});
      await restarted.ready;

      expect(restarted.state.conflicts.map((m) => m.id), ['conflicted']);
      expect(restarted.state.pending, isEmpty);
    });

    test('a handler that throws is treated as a retryable failure, not a crash',
        () async {
      final store = _InMemoryOfflineQueueStore();
      final controller = OfflineQueueController(store, {
        'test_kind': (payload) async => throw Exception('network down'),
      });
      await controller.ready;
      await controller.enqueue(_mutation());

      await controller.flush();

      expect(controller.state.pending, hasLength(1));
      expect(controller.state.pending.single.attemptCount, 1);
    });

    test(
        'a mutation enqueued while flush is awaiting a handler survives the flush',
        () async {
      final store = _InMemoryOfflineQueueStore();
      final handlerGate = Completer<void>(), started = Completer<void>();
      late OfflineQueueController controller;
      controller = OfflineQueueController(store, {
        'test_kind': (payload) async {
          started.complete();
          await handlerGate.future;
          return const MutationResult(MutationOutcome.applied);
        },
      });
      await controller.ready;
      await controller.enqueue(_mutation(id: 'first'));

      final flushing = controller.flush();
      await started.future;
      // flush() is now suspended inside the handler; this arrives mid-sync.
      await controller.enqueue(_mutation(id: 'arrived-during-sync'));
      handlerGate.complete();
      await flushing;

      expect(
        controller.state.pending.map((m) => m.id),
        ['arrived-during-sync'],
      );
      expect(store.saved.map((m) => m.id), ['arrived-during-sync']);
    });

    test('a reconnect during a flush gives pending writes a follow-up pass',
        () async {
      final store = _InMemoryOfflineQueueStore();
      final started = Completer<void>();
      final reconnect = Completer<void>();
      var calls = 0;
      final controller = OfflineQueueController(store, {
        'test_kind': (_) async {
          if (++calls == 1) {
            started.complete();
            await reconnect.future;
            throw const SocketException('connection dropped');
          }
          return const MutationResult(MutationOutcome.applied);
        },
      });
      addTearDown(controller.dispose);
      await controller.enqueue(_mutation());

      final flushing = controller.flush();
      await started.future;
      final again = controller.flush();
      reconnect.complete();
      await again;

      // Whoever asks during a flush (a sign-out) waits for all of it.
      expect(calls, 2);
      expect(controller.state.pending, isEmpty);
      await flushing;
      expect(controller.state.pending, isEmpty);
      expect(store.saved, isEmpty);
    });

    test('clearAll during a flush is not undone when the flush finishes',
        () async {
      final store = _InMemoryOfflineQueueStore();
      final handlerGate = Completer<void>();
      final controller = OfflineQueueController(store, {
        'test_kind': (payload) async {
          await handlerGate.future;
          return const MutationResult(MutationOutcome.conflict);
        },
      });
      await controller.ready;
      await controller.enqueue(_mutation(id: 'old-user'));
      await controller.enqueue(_mutation(id: 'old-user-2'));

      final flushing = controller.flush();
      await controller.clearAll(); // sign-out while the flush is mid-handler
      handlerGate.complete();
      await flushing;

      expect(controller.state.pending, isEmpty);
      expect(controller.state.conflicts, isEmpty);
      expect(store.saved, isEmpty);
    });

    test('sign-out stops handlers for later entries in an active flush',
        () async {
      final store = _InMemoryOfflineQueueStore();
      final gate = Completer<void>();
      final started = Completer<void>();
      var calls = 0;
      String? userId = 'user-a';
      final controller = OfflineQueueController(
        store,
        {
          'test_kind': (payload) async {
            calls++;
            if (!started.isCompleted) started.complete();
            await gate.future;
            return const MutationResult(MutationOutcome.applied);
          },
        },
        currentUserId: () => userId,
      );
      await controller.ready;
      await controller.enqueue(_mutation(id: 'first'));
      await controller.enqueue(_mutation(id: 'second'));

      final flushing = controller.flush();
      await started.future;
      await controller.clearAll();
      userId = null;
      gate.complete();
      await flushing;

      expect(calls, 1);
      expect(store.saved, isEmpty);
    });

    test('signed-out sessions never replay another user queue', () async {
      final store = _InMemoryOfflineQueueStore();
      var calls = 0;
      String? userId = 'user-a';
      final controller = OfflineQueueController(
        store,
        {
          'test_kind': (payload) async {
            calls++;
            return const MutationResult(MutationOutcome.applied);
          },
        },
        currentUserId: () => userId,
      );
      await controller.ready;
      await controller.enqueue(_mutation());
      userId = null;

      await controller.flush();

      expect(calls, 0);
      expect(store.saved, hasLength(1));
    });

    test('overlapping writes persist in order, ending on the latest queue',
        () async {
      final store = _SlowFirstWriteStore();
      final controller = OfflineQueueController(store, const {});
      await controller.ready;

      final first = controller.enqueue(_mutation(id: 'a'));
      final second = controller.enqueue(_mutation(id: 'b'));
      await Future.wait([first, second]);

      // The first write is deliberately slow; without serialization it would finish last and
      // leave only [a] on disk.
      expect(store.saved.map((m) => m.id), ['a', 'b']);
    });

    test('dismissConflict removes it from the conflicts list', () async {
      final store = _InMemoryOfflineQueueStore();
      final controller = OfflineQueueController(store, {
        'test_kind': (payload) async =>
            const MutationResult(MutationOutcome.conflict),
      });
      await controller.ready;
      await controller.enqueue(_mutation(id: 'conflicted'));
      await controller.flush();
      expect(controller.state.conflicts, hasLength(1));

      await controller.dismissConflict('conflicted');

      expect(controller.state.conflicts, isEmpty);
    });

    test(
        'a mutation with no registered handler stays pending rather than being dropped',
        () async {
      final store = _InMemoryOfflineQueueStore();
      final controller = OfflineQueueController(store, const {});
      await controller.ready;
      await controller.enqueue(_mutation(kind: 'unknown_kind'));

      await controller.flush();

      expect(controller.state.pending, hasLength(1));
    });

    test('an unreadable store starts empty and enqueue still works', () async {
      final controller =
          OfflineQueueController(_UnreadableOfflineQueueStore(), const {});

      await controller.ready;
      await controller.enqueue(_mutation(id: 'after-corruption'));

      expect(controller.state.pending.map((m) => m.id), ['after-corruption']);
    });

    test(
        'transport failures do not count toward the retry limit: the mutation '
        'stays pending and is never moved to conflicts', () async {
      final store = _InMemoryOfflineQueueStore();
      final controller = OfflineQueueController(store, {
        'test_kind': (payload) async => throw const SocketException('offline'),
      });
      await controller.ready;
      await controller.enqueue(_mutation(id: 'offline-write'));

      for (var i = 0; i < kMaxMutationAttempts + 3; i++) {
        await controller.flush();
      }

      expect(controller.state.conflicts, isEmpty);
      expect(controller.state.pending, hasLength(1));
      expect(controller.state.pending.single.attemptCount, 0);
    });

    test('a thrown non-transport error counts as a server-answered attempt',
        () async {
      final store = _InMemoryOfflineQueueStore();
      final controller = OfflineQueueController(store, {
        'test_kind': (payload) async => throw StateError('server said no'),
      });
      await controller.ready;
      await controller.enqueue(_mutation(id: 'rejected'));

      for (var i = 0; i < kMaxMutationAttempts; i++) {
        await controller.flush();
      }

      expect(controller.state.pending, isEmpty);
      expect(controller.state.conflicts.single.id, 'rejected');
    });

    test(
        'sign-out removes only the signed-out user and keeps other users\' '
        'conflicts and pending writes', () async {
      final store = _InMemoryOfflineQueueStore();
      String? userId = 'user-a';
      final controller = OfflineQueueController(
        store,
        {
          'test_kind': (payload) async =>
              const MutationResult(MutationOutcome.conflict),
        },
        currentUserId: () => userId,
      );
      await controller.ready;
      await controller.enqueue(_mutation(id: 'a-conflict'));
      await controller.flush();
      userId = 'user-b';
      await controller.enqueue(_mutation(id: 'b-pending'));

      await controller.clearAll();

      expect(controller.state.conflicts.map((m) => m.id), ['a-conflict']);
      expect(controller.state.pending, isEmpty);
      expect(store.saved.map((m) => m.id), ['a-conflict']);
    });

    test('clearAll(forUserId) prunes the named user after the session is gone',
        () async {
      final store = _InMemoryOfflineQueueStore();
      String? userId = 'user-a';
      final controller = OfflineQueueController(
        store,
        const {},
        currentUserId: () => userId,
      );
      await controller.ready;
      await controller.enqueue(_mutation(id: 'a-pending'));
      userId = 'user-b';
      await controller.enqueue(_mutation(id: 'b-pending'));
      userId = null; // server-initiated sign-out: no current user any more

      await controller.clearAll(forUserId: 'user-a');

      expect(controller.state.pending.map((m) => m.id), ['b-pending']);
      expect(store.saved.map((m) => m.id), ['b-pending']);
    });

    test('load drops legacy null-owner rows and rewrites the store', () async {
      final store = _InMemoryOfflineQueueStore()
        ..saved = [
          PendingMutation(
            id: 'orphan',
            kind: 'test_kind',
            payload: const {},
            createdAt: DateTime(2026),
          ),
          PendingMutation(
            id: 'owned',
            kind: 'test_kind',
            payload: const {},
            createdAt: DateTime(2026),
            userId: 'user-a',
          ),
        ];
      final controller = OfflineQueueController(
        store,
        const {},
        currentUserId: () => 'user-a',
      );
      await controller.ready;

      expect(controller.state.pending.map((m) => m.id), ['owned']);
      expect(store.saved.map((m) => m.id), ['owned']);
    });

    test('clearAll drops null-owner orphans even when the owner is unknown',
        () async {
      final store = _InMemoryOfflineQueueStore()
        ..saved = [
          PendingMutation(
            id: 'orphan',
            kind: 'test_kind',
            payload: const {},
            createdAt: DateTime(2026),
          ),
          PendingMutation(
            id: 'owned',
            kind: 'test_kind',
            payload: const {},
            createdAt: DateTime(2026),
            userId: 'user-b',
          ),
        ];
      // No current-user callback: load keeps the orphan (auth not wired). clearAll
      // still prunes null-owner rows as sign-out hygiene.
      final controller = OfflineQueueController(store, const {});
      await controller.ready;
      expect(controller.state.pending.map((m) => m.id).toSet(), {
        'orphan',
        'owned',
      });

      await controller.clearAll(forUserId: null);

      expect(controller.state.pending.map((m) => m.id), ['owned']);
      expect(store.saved.map((m) => m.id), ['owned']);
    });

    test('forUser exposes only the named users pending writes and conflicts',
        () async {
      final store = _InMemoryOfflineQueueStore();
      String? userId = 'user-a';
      final controller = OfflineQueueController(
        store,
        {
          'test_kind': (payload) async =>
              const MutationResult(MutationOutcome.conflict),
        },
        currentUserId: () => userId,
      );
      await controller.ready;
      await controller.enqueue(_mutation(id: 'a-conflict'));
      await controller.flush();
      await controller.enqueue(_mutation(id: 'a-pending'));
      userId = 'user-b';
      await controller.enqueue(_mutation(id: 'b-pending'));

      final forB = controller.state.forUser('user-b');
      expect(forB.pending.map((m) => m.id), ['b-pending']);
      expect(forB.conflicts, isEmpty);

      final forA = controller.state.forUser('user-a');
      expect(forA.pending.map((m) => m.id), ['a-pending']);
      expect(forA.conflicts.map((m) => m.id), ['a-conflict']);
    });

    test('dismissConflict ignores entries owned by another user', () async {
      final store = _InMemoryOfflineQueueStore();
      String? userId = 'user-a';
      final controller = OfflineQueueController(
        store,
        {
          'test_kind': (payload) async =>
              const MutationResult(MutationOutcome.conflict),
        },
        currentUserId: () => userId,
      );
      await controller.ready;
      await controller.enqueue(_mutation(id: 'a-conflict'));
      await controller.flush();

      userId = 'user-b';
      await controller.dismissConflict('a-conflict');
      expect(controller.state.conflicts.map((m) => m.id), ['a-conflict']);
      expect(store.saved.map((m) => m.id), ['a-conflict']);

      userId = 'user-a';
      await controller.dismissConflict('a-conflict');
      expect(controller.state.conflicts, isEmpty);
      expect(store.saved, isEmpty);
    });

    test(
        'when the user changes mid-flush, mutations already applied are removed '
        'before returning so they are not replayed', () async {
      final store = _InMemoryOfflineQueueStore();
      final gate = Completer<void>();
      final started = Completer<void>();
      String? userId = 'user-a';
      var calls = 0;
      final controller = OfflineQueueController(
        store,
        {
          'test_kind': (payload) async {
            calls++;
            if (payload['value'] == 2) {
              if (!started.isCompleted) started.complete();
              await gate.future;
            }
            return const MutationResult(MutationOutcome.applied);
          },
        },
        currentUserId: () => userId,
      );
      await controller.ready;
      await controller.enqueue(_mutation(id: 'first'));
      await controller.enqueue(
        PendingMutation(
          id: 'second',
          kind: 'test_kind',
          payload: const {'value': 2},
          createdAt: DateTime(2026),
        ),
      );
      await controller.enqueue(_mutation(id: 'third'));

      final flushing = controller.flush();
      await started.future;
      userId = 'user-b';
      gate.complete();
      await flushing;

      expect(calls, 2);
      expect(controller.state.pending.map((m) => m.id), ['third']);
      expect(store.saved.map((m) => m.id), ['third']);
    });

    group('enqueue with supersede', () {
      PendingMutation change(String id, String record, {String? userId}) =>
          PendingMutation(
            id: id,
            kind: 'test_kind',
            payload: {'record': record, 'token': 'token-of-$id'},
            createdAt: DateTime(2026),
            userId: userId,
          );

      /// Replaces a queued change to the same record, keeping the queued one's token.
      PendingMutation? sameRecord(
        PendingMutation queued,
        PendingMutation next,
      ) {
        if (queued.payload['record'] != next.payload['record']) return null;
        return PendingMutation(
          id: next.id,
          kind: next.kind,
          payload: {...next.payload, 'token': queued.payload['token']},
          createdAt: next.createdAt,
          userId: next.userId,
        );
      }

      test('replaces the pending change it matches and keeps the others',
          () async {
        final store = _InMemoryOfflineQueueStore();
        final controller = OfflineQueueController(store, const {});
        await controller.ready;
        await controller.enqueue(change('a1', 'a'));
        await controller.enqueue(change('b1', 'b'));

        await controller.enqueue(change('a2', 'a'), supersede: sameRecord);

        expect(controller.state.pending.map((m) => m.id), ['b1', 'a2']);
        expect(controller.state.pending.last.payload['token'], 'token-of-a1');
        expect(store.saved.map((m) => m.id), ['b1', 'a2']);
      });

      test("never replaces another user's pending change", () async {
        final store = _InMemoryOfflineQueueStore();
        String? userId = 'user-a';
        final controller = OfflineQueueController(
          store,
          const {},
          currentUserId: () => userId,
        );
        await controller.ready;
        await controller.enqueue(change('a1', 'a'));
        userId = 'user-b';

        await controller.enqueue(change('a2', 'a'), supersede: sameRecord);

        expect(controller.state.pending.map((m) => m.id), ['a1', 'a2']);
        expect(controller.state.pending.last.userId, 'user-b');
        expect(controller.state.pending.last.payload['token'], 'token-of-a2');
      });

      test('a conflicted change is not replaced', () async {
        final store = _InMemoryOfflineQueueStore();
        final controller = OfflineQueueController(store, {
          'test_kind': (payload) async =>
              const MutationResult(MutationOutcome.conflict),
        });
        await controller.ready;
        await controller.enqueue(change('a1', 'a'));
        await controller.flush();

        await controller.enqueue(change('a2', 'a'), supersede: sameRecord);

        expect(controller.state.conflicts.map((m) => m.id), ['a1']);
        expect(controller.state.pending.single.payload['token'], 'token-of-a2');
      });

      test('replacing a change that a flush is applying keeps the new one',
          () async {
        final store = _InMemoryOfflineQueueStore();
        final gate = Completer<void>(), started = Completer<void>();
        final controller = OfflineQueueController(store, {
          'test_kind': (payload) async {
            started.complete();
            await gate.future;
            return const MutationResult(MutationOutcome.applied);
          },
        });
        await controller.ready;
        await controller.enqueue(change('a1', 'a'));

        final flushing = controller.flush();
        await started.future;
        await controller.enqueue(change('a2', 'a'), supersede: sameRecord);
        gate.complete();
        await flushing;

        expect(controller.state.pending.map((m) => m.id), ['a2']);
        expect(store.saved.map((m) => m.id), ['a2']);
      });
    });

    group('two browser tabs share one stored queue', () {
      late _InMemoryOfflineQueueStore store;
      late List<String> sent;
      Future<OfflineQueueController> tab({bool online = true}) async {
        final controller = OfflineQueueController(
          store,
          {
            'test_kind': (payload) async {
              if (!online) throw const SocketException('offline');
              sent.add('sent');
              return const MutationResult(MutationOutcome.applied);
            },
          },
          storeIsShared: true,
        );
        addTearDown(controller.dispose);
        await controller.ready;
        return controller;
      }

      Iterable<String> stored() => store.saved.map((m) => m.id);
      setUp(() {
        store = _InMemoryOfflineQueueStore();
        sent = [];
      });

      test("neither a save nor an idle flush drops the other tab's work",
          () async {
        final first = await tab(online: false);
        final second = await tab(online: false);
        await first.enqueue(_mutation(id: 'first'));
        await second.flush();
        expect(stored(), ['first']);

        await second.enqueue(_mutation(id: 'second'));
        expect(stored().toSet(), {'first', 'second'});
        await first.enqueue(_mutation(id: 'third'));
        expect(stored().toSet(), {'first', 'second', 'third'});
      });

      test('a change saved while another tab is saving is not lost', () async {
        // The store takes time, and as in a browser only one tab changes it at a time.
        final slow = _SlowStore(store);
        Future<void> lock = Future.value();
        Future<void> exclusively(Future<void> Function() change) =>
            lock = lock.then((_) => change());
        OfflineQueueController open(MutationHandler handler) {
          final controller = OfflineQueueController(
            slow,
            {'test_kind': handler},
            storeIsShared: true,
            exclusively: exclusively,
          );
          addTearDown(controller.dispose);
          return controller;
        }

        for (var delay = 0; delay < 8; delay++) {
          store.saved = const [];
          final a = open(
            (_) async => const MutationResult(MutationOutcome.applied),
          );
          // A refused attempt is recorded, which saves the queue.
          final b = open(
            (_) async => const MutationResult(MutationOutcome.retryableFailure),
          );
          await Future.wait([a.ready, b.ready]);
          await b.enqueue(_mutation(id: 'b'));
          final flushing = b.flush();
          await Future<void>.delayed(Duration(milliseconds: delay));
          await a.enqueue(_mutation(id: 'a'));
          await flushing;
          expect(stored().toSet(), {'a', 'b'}, reason: 'after $delay ms');
          expect(a.state.pending.map((m) => m.id), contains('a'));
        }
      });

      test('unsent work is counted across tabs', () async {
        final first = await tab(online: false);
        final second = await tab(online: false);
        await first.enqueue(_mutation(id: 'first'));
        await second.enqueue(_mutation(id: 'second'));
        expect(await first.unsentCount(_mutation().userId), 2);
        expect(await first.unsentCount('someone-else'), 0);
      });

      test('what one tab sent is neither sent nor saved again by the other',
          () async {
        await (await tab(online: false)).enqueue(_mutation());
        final first = await tab();
        final second = await tab();
        await first.flush();
        await second.flush();
        await second.enqueue(_mutation(id: 'm2'));

        expect(sent, ['sent']);
        expect(second.state.pending.map((m) => m.id), ['m2']);
        expect(stored(), ['m2']);
      });

      test('a queue that cannot be read is never saved over', () async {
        store.saved = [_mutation(id: 'earlier')];
        store.failReads = true;
        final controller = await tab(online: false);
        expect(await controller.enqueue(_mutation(id: 'new')), isFalse);
        expect(stored(), ['earlier']);
        expect(controller.state.pending.map((m) => m.id), ['new']);

        // The next pass that can read it saves both.
        store.failReads = false;
        await controller.flush();
        expect(stored().toSet(), {'earlier', 'new'});
        expect(await controller.enqueue(_mutation(id: 'more')), isTrue);
      });

      test("an older copy does not undo another tab's conflict", () async {
        store.saved = [_mutation()];
        final refused = OfflineQueueController(
          store,
          {
            'test_kind': (_) async => const MutationResult(
                  MutationOutcome.conflict,
                  message: 'changed by someone else',
                ),
          },
          storeIsShared: true,
        );
        addTearDown(refused.dispose);
        final stale = await tab();
        await refused.flush();

        await stale.enqueue(_mutation(id: 'unrelated'));
        expect(
          store.saved.singleWhere((m) => m.id == 'm1').conflictReason,
          'changed by someone else',
        );
        expect(stale.state.conflicts.map((m) => m.id), ['m1']);
        await stale.flush();
        expect(sent, ['sent']);

        // Resolving it in one tab resolves it in both.
        await stale.dismissConflict('m1');
        await refused.flush();
        expect(refused.state.conflicts, isEmpty);
        expect(stored(), isEmpty);
      });

      test("a newer change does not erase another tab's conflict", () async {
        store.saved = [_mutation()];
        final refused = OfflineQueueController(
          store,
          {
            'test_kind': (_) async =>
                const MutationResult(MutationOutcome.conflict),
          },
          storeIsShared: true,
        );
        addTearDown(refused.dispose);
        final stale = await tab(online: false);
        await refused.flush();
        await stale.enqueue(_mutation(id: 'm2'), supersede: (_, next) => next);
        expect(
          {for (final m in store.saved) m.id: m.isConflict},
          {'m1': true, 'm2': false},
        );
      });

      test('a save that failed behind one that worked is tried again',
          () async {
        final controller = await tab(online: false);
        store.writeGate = Completer();
        final first = controller.enqueue(_mutation(id: 'one'));
        await pumpEventQueue();
        final second = controller.enqueue(_mutation(id: 'two'));
        await pumpEventQueue();
        store.writeGate!.complete();
        store.writeGate = null;
        expect(await first, isTrue);
        store.failWrites = true;
        expect(await second, isFalse);
        expect(controller.state.storeBehind, isTrue);

        store.failWrites = false;
        await controller.flush();
        expect(stored(), ['one', 'two']);
        expect(controller.state.storeBehind, isFalse);
      });

      test('work outlives a stored queue that got damaged', () async {
        final offline = await tab(online: false);
        await offline.enqueue(_mutation());
        store
          ..damaged = true
          ..saved = const [];
        await offline.flush();
        expect(offline.state.pending.map((m) => m.id), ['m1']);
        expect(stored(), ['m1']);
      });

      test('signing out drops what is being taken in from another tab',
          () async {
        OfflineQueueController open() {
          final controller = OfflineQueueController(
            store,
            {'test_kind': (_) async => throw const SocketException('offline')},
            currentUserId: () => 'u',
            storeIsShared: true,
          );
          addTearDown(controller.dispose);
          return controller;
        }

        final a = open();
        final b = open();
        await Future.wait([a.ready, b.ready]);
        await b.enqueue(_mutation());
        store.readGate = Completer();
        final flushing = a.flush();
        await pumpEventQueue();
        final clearing = a.clearAll(forUserId: 'u');
        await pumpEventQueue();
        store.readGate!.complete();
        store.readGate = null;
        await Future.wait([clearing, flushing]);
        expect(stored(), isEmpty);
        expect(a.state.pending, isEmpty);
      });

      test('counting unsent work does not wait for storage that is busy',
          () async {
        final controller = await tab(online: false);
        store.failWrites = true;
        await controller.enqueue(_mutation());
        store
          ..failWrites = false
          ..writeGate = Completer();
        final saving = controller.enqueue(_mutation(id: 'm2'));
        await pumpEventQueue();
        expect(
          await controller
              .unsentCount(null)
              .timeout(const Duration(seconds: 4)),
          2,
        );
        store.writeGate!.complete();
        await saving;
      });

      test('work of a tab that was closed is sent by the one still open',
          () async {
        final open = await tab();
        final closed = await tab(online: false);
        await closed.enqueue(_mutation());
        await open.flush();
        expect(sent, ['sent']);
        expect(stored(), isEmpty);
      });

      test('two tabs reconnecting together send a change once', () async {
        for (final outcome in [
          MutationOutcome.applied,
          MutationOutcome.retryableFailure,
        ]) {
          store.saved = [_mutation()];
          Future<void> turn = Future.value();
          final calls = <String>[];
          OfflineQueueController open(String name) {
            final controller = OfflineQueueController(
              store,
              {
                'test_kind': (_) async {
                  calls.add(name);
                  await Future<void>.delayed(const Duration(milliseconds: 5));
                  return MutationResult(outcome);
                },
              },
              storeIsShared: true,
              whileSending: (send) => turn = turn.then((_) => send()),
            );
            addTearDown(controller.dispose);
            return controller;
          }

          final a = open('a');
          final b = open('b');
          await Future.wait([a.ready, b.ready]);
          await Future.wait([a.flush(), b.flush()]);
          expect(calls, ['a'], reason: '$outcome');

          // Something that failed is tried again on the next occasion, by either.
          await b.flush();
          expect(
            calls,
            outcome == MutationOutcome.applied ? ['a'] : ['a', 'b'],
          );
        }
      });

      test('work that could not be read at launch is kept, then sent',
          () async {
        store.saved = [_mutation(id: 'earlier')];
        store.failReads = true;
        final controller = await tab();
        store.failReads = false;
        await controller.enqueue(_mutation(id: 'new'));
        expect(stored().toSet(), {'earlier', 'new'});

        await controller.flush();
        expect(sent, hasLength(2));
        expect(stored(), isEmpty);
      });
    });

    group('dependsOn', () {
      PendingMutation child() => PendingMutation(
            id: 'child',
            kind: 'child_kind',
            payload: const {},
            createdAt: DateTime(2026),
            dependsOn: 'parent',
          );

      test(
          'a mutation is not attempted while the one it depends on is still '
          'pending, then runs in the pass that applies it', () async {
        final store = _InMemoryOfflineQueueStore();
        var parentOnline = false;
        var childCalls = 0;
        final controller = OfflineQueueController(store, {
          'test_kind': (payload) async {
            if (!parentOnline) throw const SocketException('offline');
            return const MutationResult(MutationOutcome.applied);
          },
          // Rejected by the server for as long as its parent does not exist there.
          'child_kind': (payload) async {
            childCalls++;
            return MutationResult(
              parentOnline
                  ? MutationOutcome.applied
                  : MutationOutcome.retryableFailure,
            );
          },
        });
        await controller.ready;
        await controller.enqueue(_mutation(id: 'parent'));
        await controller.enqueue(child());

        for (var i = 0; i < kMaxMutationAttempts + 1; i++) {
          await controller.flush();
        }

        expect(childCalls, 0);
        expect(controller.state.conflicts, isEmpty);
        expect(controller.state.pending.last.attemptCount, 0);

        parentOnline = true;
        await controller.flush();

        expect(childCalls, 1);
        expect(controller.state.pending, isEmpty);
        expect(store.saved, isEmpty);
      });

      test('runs normally when the mutation it names is not queued', () async {
        final store = _InMemoryOfflineQueueStore();
        final controller = OfflineQueueController(store, {
          'child_kind': (payload) async =>
              const MutationResult(MutationOutcome.applied),
        });
        await controller.ready;
        await controller.enqueue(child());

        await controller.flush();

        expect(controller.state.pending, isEmpty);
      });

      test('survives a save and reload', () {
        final restored = PendingMutation.fromJson(child().toJson());

        expect(restored.dependsOn, 'parent');
        expect(restored.withIncrementedAttempt().dependsOn, 'parent');
        expect(restored.withConflict(null).dependsOn, 'parent');
      });
    });
  });
}

class _UnreadableOfflineQueueStore implements OfflineQueueStore {
  @override
  Future<List<PendingMutation>> loadAll() async =>
      throw const FormatException('corrupt blob');

  @override
  Future<void> saveAll(List<PendingMutation> mutations) async {}
}
