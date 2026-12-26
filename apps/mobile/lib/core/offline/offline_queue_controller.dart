import 'package:flutter/foundation.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../platform/browser_tabs.dart';
import '../errors/transport_failure.dart';
import 'offline_queue_store.dart';
import 'pending_mutation.dart';

/// A mutation stays queued for retry at most this many times before it is treated the same
/// as a conflict (surfaced to the user rather than retried forever in the background).
const int kMaxMutationAttempts = 5;

/// What to tell someone whose change was queued, given what [OfflineQueueController.enqueue]
/// returned.
String queuedOfflineMessage({required bool saved}) => saved
    ? "Saved offline — this will sync once you're back online."
    : "This isn't saved on your device yet. Keep the app open until you're back online.";

class OfflineQueueState {
  const OfflineQueueState({
    this.pending = const [],
    this.conflicts = const [],
    this.storeBehind = false,
  });

  final List<PendingMutation> pending;

  /// Mutations that failed because someone else changed the record first, or that exceeded
  /// [kMaxMutationAttempts]. Never auto-resolved — a feature screen should show these and let
  /// the person decide (discard the local change, or re-view the current record and redo it),
  /// per the migration plan's "never silently overwrite a manager's changes" requirement.
  final List<PendingMutation> conflicts;

  /// Whether the last read or save of the stored queue failed. It may then hold work that is not
  /// here, or lack some that is, so it has to be tried again even with nothing pending.
  final bool storeBehind;

  /// The slice of the queue owned by [userId]. The queue is shared by everyone who signs in
  /// on a device, so any screen that shows or acts on queued work must view it through this
  /// (or [userOfflineQueueProvider]) rather than reading `pending`/`conflicts` directly.
  OfflineQueueState forUser(String? userId) => OfflineQueueState(
        pending:
            pending.where((m) => m.userId == userId).toList(growable: false),
        conflicts:
            conflicts.where((m) => m.userId == userId).toList(growable: false),
      );

  OfflineQueueState copyWith({
    List<PendingMutation>? pending,
    List<PendingMutation>? conflicts,
    bool? storeBehind,
  }) =>
      OfflineQueueState(
        pending: pending ?? this.pending,
        conflicts: conflicts ?? this.conflicts,
        storeBehind: storeBehind ?? this.storeBehind,
      );
}

/// Feature-agnostic: each feature registers a [MutationHandler] for the mutation `kind`(s) it
/// queues (see TasksRepository/TaskListScreen for the first consumer) rather than this class
/// knowing about tasks, checklists, or incidents itself.
class OfflineQueueController extends StateNotifier<OfflineQueueState> {
  OfflineQueueController(
    this._store,
    this._handlers, {
    String? Function()? currentUserId,
    bool storeIsShared = kIsWeb,
    Future<void> Function(Future<void> Function() change)? exclusively,
    Future<void> Function(Future<void> Function() send)? whileSending,
  })  : _currentUserId = currentUserId,
        _storeIsShared = storeIsShared,
        _exclusively = exclusively ??
            ((change) =>
                inOneTabAtATime('venuewrangler-offline-queue', change)),
        _whileSending = whileSending ??
            ((send) => inOneTabAtATime(
                  'venuewrangler-offline-send',
                  send,
                  patience: const Duration(minutes: 1),
                )),
        super(const OfflineQueueState()) {
    _loaded = _load();
  }

  final OfflineQueueStore _store;
  final Map<String, MutationHandler> _handlers;
  final String? Function()? _currentUserId;

  /// Whether other controllers write to the same store (browser tabs). Where none do, an entry
  /// missing from the store was lost, not sent, so the copy held here is kept.
  final bool _storeIsShared;

  /// Runs a change to the store while no other tab is making one. Rereading the queue and saving
  /// it are separate steps, and what another tab saved in between would be lost.
  final Future<void> Function(Future<void> Function() change) _exclusively;

  /// Runs a pass over the queue while no other tab is sending. The browser ends a tab's turn when
  /// the tab closes, so a crash leaves nothing to clean up. A tab that takes very long loses its
  /// turn, which can send a change twice: every handler has to be safe to repeat.
  final Future<void> Function(Future<void> Function() send) _whileSending;
  late final Future<void> _loaded;
  Future<void>? _flushing;
  bool _flushRequested = false;
  String? _nextFlushUserId;
  int _queueGeneration = 0;

  // On the web every tab has its own controller over the same stored queue, and each save
  // replaces the whole of it, so the two are merged first (see [_merge]). These tell apart what
  // another tab added (never seen here) and what another tab finished with (in the store when it
  // was last read or saved, and since gone).
  final _known = <String>{};
  Set<String> _stored = const {};

  // Every write to the store goes through this chain so two overlapping writes (an enqueue
  // landing while flush() is saving) can never finish out of order and persist a stale list.
  // Each link saves whatever state.pending is *when it runs*, not a snapshot taken earlier.
  Future<void> _writeChain = Future<void>.value();

  /// Completes once the stored queue has been read. Never completes with an error: an
  /// unreadable store starts the queue empty (see [_load]).
  Future<void> get ready => _loaded;

  Future<void> _load() async {
    try {
      if (await _merge()) await _persist();
    } catch (error) {
      // An unreadable queue must never wedge offline writes for the whole session. It is read
      // again before anything is sent, and never saved over without being read.
      debugPrint('Offline queue could not be read; starting empty: $error');
      _setStoreBehind(true);
    }
  }

  void _setStoreBehind(bool behind) {
    if (mounted && state.storeBehind != behind) {
      state = state.copyWith(storeBehind: behind);
    }
  }

  /// [supersede] lets a feature keep one queued change per record. It is called with each
  /// change the same user still has pending and the new one; where it returns a mutation, the
  /// pending change is dropped, and what the oldest such call returned is queued instead of
  /// [mutation]. Returning null leaves that pending change alone.
  ///
  /// Returns whether the change is stored on this device. When it is not, it is kept in memory
  /// and both saving and sending are tried again, but closing the app loses it: say so (see
  /// [queuedOfflineMessage]).
  Future<bool> enqueue(
    PendingMutation mutation, {
    PendingMutation? Function(PendingMutation queued, PendingMutation next)?
        supersede,
  }) async {
    await _loaded;
    final stamped = mutation.userId != null
        ? mutation
        : PendingMutation(
            id: mutation.id,
            kind: mutation.kind,
            payload: mutation.payload,
            createdAt: mutation.createdAt,
            attemptCount: mutation.attemptCount,
            userId: _currentUserId?.call(),
            conflictReason: mutation.conflictReason,
            dependsOn: mutation.dependsOn,
          );
    // Another tab may have sent the change this one replaces, or recorded a conflict on it.
    if (supersede != null && _storeIsShared) await _refresh(save: false);
    final kept = <PendingMutation>[];
    PendingMutation? merged;
    for (final queued in state.pending) {
      final replacement = supersede != null && queued.userId == stamped.userId
          ? supersede(queued, stamped)
          : null;
      if (replacement == null) {
        kept.add(queued);
      } else {
        merged ??= replacement;
      }
    }
    final queued = merged ?? stamped;
    _known.add(queued.id);
    state = state.copyWith(pending: [...kept, queued]);
    return _tryPersist();
  }

  /// Saves the queue, merged with what other tabs saved. Fails, changing nothing, when the stored
  /// queue cannot be read: saving over it would erase whatever it holds. Entries of [dropUserId]
  /// are dropped, whichever tab they came from.
  Future<void> _persist({String? dropUserId}) {
    // Conflicts are persisted alongside pending so they survive an app restart; _merge() splits
    // them back apart via isConflict.
    final write = _writeChain.then(
      (_) => _exclusively(() async {
        await _merge(dropUserId: dropUserId);
        final entries = [...state.pending, ...state.conflicts];
        await _store.saveAll(entries);
        _stored = {for (final m in entries) m.id};
        _setStoreBehind(false);
      }),
    );
    // A failed write must not wedge every later one; the caller still sees its own error.
    _writeChain = write.then((_) {}, onError: (_) => _setStoreBehind(true));
    return write;
  }

  /// [_persist], reporting whether it worked. What could not be saved is saved by the next flush
  /// that can.
  Future<bool> _tryPersist() async {
    try {
      await _persist();
      return true;
    } catch (error) {
      debugPrint('Offline queue could not be saved: $error');
      return false;
    }
  }

  /// Rereads the store and brings this controller's queue up to date with it: takes in what
  /// another tab added, drops what another tab finished with, and keeps the further along of two
  /// copies, so a conflict one tab recorded is never undone by another tab's older copy. Returns
  /// whether the store needs saving, because entries in it were dropped or became conflicts.
  /// Throws when the store cannot be read. Only runs inside [_writeChain], so no save of this
  /// controller's own can be in progress.
  Future<bool> _merge({String? dropUserId}) async {
    final loaded = await _store.loadAll();
    if (!mounted) return false;
    final stored = {
      for (final m in loaded ?? const <PendingMutation>[]) m.id: m,
    };
    var changed = false;
    // Nothing usable is stored: what is here is all there is.
    var needsSave = loaded == null &&
        (state.pending.isNotEmpty || state.conflicts.isNotEmpty);
    final merged = <PendingMutation>[];
    for (final ours in [...state.pending, ...state.conflicts]) {
      if (dropUserId != null && ours.userId == dropUserId) {
        changed = true;
        continue;
      }
      final theirs = stored[ours.id];
      if (theirs == null) {
        // Where nothing else writes to the store, a missing entry was lost, not sent.
        if (loaded != null && _storeIsShared && _stored.contains(ours.id)) {
          changed = true;
        } else {
          merged.add(ours);
        }
        continue;
      }
      final latest = ours.mergedWith(theirs);
      if (!identical(latest, ours)) changed = true;
      merged.add(latest);
    }
    final added = <PendingMutation>[];
    for (final m in stored.values) {
      // Known and not in this queue: finished with here, and not saved yet.
      if (!_known.add(m.id)) continue;
      // When auth is wired, legacy rows without a userId never flush or prune by owner.
      // Drop them so they cannot linger in encrypted storage. Controllers without a
      // current-user callback (unit tests) keep null-owner rows as before.
      if ((_currentUserId != null && m.userId == null) ||
          (dropUserId != null && m.userId == dropUserId)) {
        needsSave = true;
        continue;
      }
      if (!m.isConflict && m.attemptCount >= kMaxMutationAttempts) {
        needsSave = true;
        added.add(
          m.withConflict(
            'This change reached the retry limit and needs your review.',
          ),
        );
      } else {
        added.add(m);
      }
    }
    _stored = stored.keys.toSet();
    if (!changed && added.isEmpty) return needsSave;
    final all = [...added, ...merged];
    // Oldest first, whichever tab a change was made in.
    if (added.isNotEmpty) {
      mergeSort(all, compare: (a, b) => a.createdAt.compareTo(b.createdAt));
    }
    state = state.copyWith(
      pending: all.where((m) => !m.isConflict).toList(growable: false),
      conflicts: all.where((m) => m.isConflict).toList(growable: false),
    );
    return needsSave;
  }

  /// Brings this controller up to date before sending anything, and saves what an earlier save
  /// could not. Without a readable store it goes on with what it has in memory.
  Future<void> _refresh({bool save = true}) async {
    var needsSave = false;
    final refresh = _writeChain.then((_) async => needsSave = await _merge());
    _writeChain = refresh.then((_) {}, onError: (_) {});
    try {
      await refresh;
    } catch (error) {
      debugPrint('Offline queue could not be reread: $error');
      _setStoreBehind(true);
      return;
    }
    if (save && mounted && (needsSave || state.storeBehind)) {
      await _tryPersist();
    }
  }

  /// How many of [userId]'s changes are waiting on this device, in any browser tab: signing out
  /// deletes them all. Counts what this tab knows of when the store does not answer quickly.
  Future<int> unsentCount(String? userId) async {
    await _loaded;
    await _refresh(save: false)
        .timeout(const Duration(seconds: 2), onTimeout: () {});
    return [...state.pending, ...state.conflicts]
        .where((m) => m.userId == userId)
        .length;
  }

  /// Sign-out: removes the signed-out user's pending writes and conflicts, and any legacy
  /// null-owner rows (which can never flush or be dismissed). Entries owned by anyone else
  /// stay queued, so a shared device never discards another person's unsynced work.
  ///
  /// [forUserId] names the user being signed out when the session is already gone (a
  /// server-initiated sign-out), where the current-user callback would report null. When it
  /// is null and there is no current user, only null-owner orphans are removed.
  Future<void> clearAll({String? forUserId}) async {
    await _loaded;
    _queueGeneration++;
    final signedOut = forUserId ?? _currentUserId?.call();
    bool shouldDrop(PendingMutation m) =>
        m.userId == null || (signedOut != null && m.userId == signedOut);
    state = state.copyWith(
      pending:
          state.pending.where((m) => !shouldDrop(m)).toList(growable: false),
      conflicts:
          state.conflicts.where((m) => !shouldDrop(m)).toList(growable: false),
    );
    await _persist(dropUserId: signedOut);
  }

  /// Discards one entry. Only the user who owns it may do so: another person on the same device
  /// must not be able to dismiss someone else's unsynced change.
  Future<void> dismissConflict(String mutationId) async {
    await _loaded;
    final currentUserId = _currentUserId;
    if (currentUserId != null) {
      final owner = currentUserId();
      final owned = [...state.pending, ...state.conflicts]
          .any((m) => m.id == mutationId && m.userId == owner);
      if (!owned) return;
    }
    // Also drop any pending children that transitively depended on the dismissed
    // mutation so they cannot later run against a missing parent.
    final removedIds = <String>{mutationId};
    var grew = true;
    while (grew) {
      grew = false;
      for (final m in state.pending) {
        if (m.dependsOn != null &&
            removedIds.contains(m.dependsOn) &&
            removedIds.add(m.id)) {
          grew = true;
        }
      }
    }
    state = state.copyWith(
      pending: state.pending
          .where((m) => !removedIds.contains(m.id))
          .toList(growable: false),
      conflicts: state.conflicts
          .where((m) => !removedIds.contains(m.id))
          .toList(growable: false),
    );
    await _tryPersist();
  }

  /// Attempts every pending mutation once, in queue order (oldest first), so an earlier
  /// change to the same record is applied — and can be conflict-detected against — before a
  /// later one. Safe to call repeatedly (e.g. on every connectivity-restored event); a second
  /// call while one is already running schedules another pass and completes with it, so a
  /// sign-out waits for what is being sent. One browser tab sends at a time: the next one first
  /// takes in what the previous one finished with, so a change is not sent twice.
  ///
  /// When auth is configured, only entries stamped for the current user run.
  /// Null-owner legacy rows are dropped on load / sign-out and are never flushed.
  Future<void> flush({String? onlyUserId}) async {
    final effectiveUserId = onlyUserId ?? _currentUserId?.call();
    if (_currentUserId != null && effectiveUserId == null) return;
    if (_flushing case final running?) {
      _flushRequested = true;
      _nextFlushUserId = effectiveUserId;
      return running;
    }
    return _flushing = _flushAll(effectiveUserId);
  }

  Future<void> _flushAll(String? effectiveUserId) async {
    try {
      var userId = effectiveUserId;
      do {
        _flushRequested = false;
        await _loaded;
        final attempts = {for (final m in state.pending) m.id: m.attemptCount};
        await _whileSending(() => _flushOnce(userId, attempts));
        if (!mounted || !_flushRequested) break;
        userId = _currentUserId == null ? _nextFlushUserId : _currentUserId();
      } while (_currentUserId == null || userId != null);
    } finally {
      _flushing = null;
      _nextFlushUserId = null;
    }
  }

  /// [attempts] are the attempts each change had when this pass was asked for.
  Future<void> _flushOnce(
    String? effectiveUserId,
    Map<String, int> attempts,
  ) async {
    await _refresh();
    if (!mounted) return;
    // Outcomes are recorded by id and applied to the queue as it is *after* the loop, not
    // to the list this loop started from: handlers are awaited, and anything enqueued (or
    // cleared by a sign-out) in the meantime must survive the flush.
    final settled = <String>{};
    final applied = <String>{};
    final conflictedIds = <String>{};
    final retried = <String, PendingMutation>{};
    final newConflicts = <PendingMutation>[];
    final generation = _queueGeneration;

    for (final mutation in List<PendingMutation>.of(state.pending)) {
      if (generation != _queueGeneration ||
          (_currentUserId != null && _currentUserId() != effectiveUserId)) {
        break;
      }
      if (!state.pending.any((m) => m.id == mutation.id) ||
          mutation.isConflict ||
          mutation.attemptCount >= kMaxMutationAttempts ||
          // Another tab tried it while this one waited its turn: once is enough for now.
          mutation.attemptCount >
              (attempts[mutation.id] ?? mutation.attemptCount) ||
          (_currentUserId != null && mutation.userId != effectiveUserId) ||
          (_currentUserId == null &&
              mutation.userId != null &&
              mutation.userId != effectiveUserId)) {
        continue;
      }
      // Not attempted while the change it depends on is still waiting (it stays in
      // state.pending until this pass ends, hence the applied check). If the parent
      // failed or conflicted, cascade-conflict this child so it never runs against
      // a missing parent (e.g., uploading orphaned Storage files).
      final dependsOn = mutation.dependsOn;
      if (dependsOn != null) {
        if (conflictedIds.contains(dependsOn) ||
            state.conflicts.any((m) => m.id == dependsOn)) {
          settled.add(mutation.id);
          conflictedIds.add(mutation.id);
          newConflicts.add(
            mutation.withConflict(
              'This change could not be saved because the item it depends on failed.',
            ),
          );
          continue;
        }
        if (!applied.contains(dependsOn) &&
            state.pending.any((m) => m.id == dependsOn)) {
          continue;
        }
      }
      final handler = _handlers[mutation.kind];
      if (handler == null) {
        // No feature has registered a handler for this kind (e.g. an older app version
        // queued it). Keep it rather than silently dropping someone's unsynced change.
        continue;
      }

      final result = await _tryApply(handler, mutation);
      if (!mounted) return;
      if (result == null) {
        // No answer from the server (still offline or the connection dropped). That is not
        // an attempt: the mutation stays exactly as it was.
        continue;
      }
      switch (result.outcome) {
        case MutationOutcome.applied:
          settled.add(mutation.id);
          applied.add(mutation.id);
        case MutationOutcome.conflict:
          settled.add(mutation.id);
          conflictedIds.add(mutation.id);
          newConflicts.add(mutation.withConflict(result.message));
        case MutationOutcome.retryableFailure:
          final attempted = mutation.withIncrementedAttempt();
          if (attempted.attemptCount >= kMaxMutationAttempts) {
            // Moves out of pending (settled) and into conflicts, never both.
            final conflicted = attempted.withConflict(
              'This change reached the retry limit and needs your review.',
            );
            settled.add(mutation.id);
            conflictedIds.add(mutation.id);
            newConflicts.add(conflicted);
          } else {
            retried[mutation.id] = attempted;
          }
      }
    }

    if (settled.isEmpty && retried.isEmpty) return;

    // Runs even when the user or the queue generation changed mid-flush: whatever the server
    // already applied must be removed now, or the next flush would replay it. Ids that a
    // sign-out already cleared are simply absent from state and ignored below.
    final queuedIds = {for (final m in state.pending) m.id};
    state = state.copyWith(
      pending: [
        for (final m in state.pending)
          if (!settled.contains(m.id)) retried[m.id] ?? m,
      ],
      conflicts: [
        ...state.conflicts,
        for (final c in newConflicts)
          if (queuedIds.contains(c.id)) c,
      ],
    );
    await _tryPersist();
  }

  /// Returns the handler's result, or a thrown error converted to a retryable failure. Returns
  /// null when the error was a transport failure: the server never answered, so the attempt
  /// must not count toward [kMaxMutationAttempts].
  Future<MutationResult?> _tryApply(
    MutationHandler handler,
    PendingMutation mutation,
  ) async {
    try {
      return await handler(mutation.payload);
    } catch (error) {
      if (isTransportFailure(error)) return null;
      // The server responded with an error, so this counts as a real attempt.
      return const MutationResult(MutationOutcome.retryableFailure);
    }
  }
}
