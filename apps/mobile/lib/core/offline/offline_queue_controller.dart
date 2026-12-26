import 'package:flutter/foundation.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../errors/transport_failure.dart';
import 'offline_queue_store.dart';
import 'pending_mutation.dart';

/// A mutation stays queued for retry at most this many times before it is treated the same
/// as a conflict (surfaced to the user rather than retried forever in the background).
const int kMaxMutationAttempts = 5;

class OfflineQueueState {
  const OfflineQueueState({this.pending = const [], this.conflicts = const []});

  final List<PendingMutation> pending;

  /// Mutations that failed because someone else changed the record first, or that exceeded
  /// [kMaxMutationAttempts]. Never auto-resolved — a feature screen should show these and let
  /// the person decide (discard the local change, or re-view the current record and redo it),
  /// per the migration plan's "never silently overwrite a manager's changes" requirement.
  final List<PendingMutation> conflicts;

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
  }) =>
      OfflineQueueState(
        pending: pending ?? this.pending,
        conflicts: conflicts ?? this.conflicts,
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
  })  : _currentUserId = currentUserId,
        super(const OfflineQueueState()) {
    _loaded = _load();
  }

  final OfflineQueueStore _store;
  final Map<String, MutationHandler> _handlers;
  final String? Function()? _currentUserId;
  late final Future<void> _loaded;
  bool _flushing = false;
  bool _flushRequested = false;
  String? _nextFlushUserId;
  int _queueGeneration = 0;

  // Every write to the store goes through this chain so two overlapping writes (an enqueue
  // landing while flush() is saving) can never finish out of order and persist a stale list.
  // Each link saves whatever state.pending is *when it runs*, not a snapshot taken earlier.
  Future<void> _writeChain = Future<void>.value();

  /// Completes once the stored queue has been read. Never completes with an error: an
  /// unreadable store starts the queue empty (see [_load]).
  Future<void> get ready => _loaded;

  Future<void> _load() async {
    List<PendingMutation> loaded;
    try {
      loaded = await _store.loadAll();
    } catch (error) {
      // A corrupt or unreadable queue must never wedge offline writes for the whole session.
      debugPrint('Offline queue could not be read; starting empty: $error');
      loaded = const [];
    }
    // When auth is wired, legacy rows without a userId never flush or prune by owner.
    // Drop them once on upgrade so they cannot linger in encrypted storage. Controllers
    // without a current-user callback (unit tests) keep null-owner rows as before.
    final droppedOrphans =
        _currentUserId != null && loaded.any((m) => m.userId == null);
    if (droppedOrphans) {
      loaded = loaded.where((m) => m.userId != null).toList(growable: false);
    }
    final conflicts = <PendingMutation>[];
    final pending = <PendingMutation>[];
    for (final m in loaded) {
      if (m.isConflict || m.attemptCount >= kMaxMutationAttempts) {
        conflicts.add(
          m.isConflict
              ? m
              : m.withConflict(
                  'This change reached the retry limit and needs your review.',
                ),
        );
      } else {
        pending.add(m);
      }
    }
    state = state.copyWith(
      pending: pending,
      conflicts: conflicts,
    );
    final needsRewrite = droppedOrphans ||
        loaded.any(
          (m) => m.attemptCount >= kMaxMutationAttempts && !m.isConflict,
        );
    if (needsRewrite) {
      try {
        await _persist();
      } catch (error) {
        debugPrint('Offline queue could not be re-saved after load: $error');
      }
    }
  }

  /// [supersede] lets a feature keep one queued change per record. It is called with each
  /// change the same user still has pending and the new one; where it returns a mutation, the
  /// pending change is dropped, and what the oldest such call returned is queued instead of
  /// [mutation]. Returning null leaves that pending change alone.
  Future<void> enqueue(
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
    state = state.copyWith(pending: [...kept, merged ?? stamped]);
    await _persist();
  }

  Future<void> _persist() {
    // Conflicts are persisted alongside pending so they survive an app restart; _load() splits
    // them back apart via isConflict.
    final write = _writeChain.then(
      (_) => _store.saveAll([...state.pending, ...state.conflicts]),
    );
    // A failed write must not wedge every later one; the caller still sees its own error.
    _writeChain = write.then((_) {}, onError: (_) {});
    return write;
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
    state = OfflineQueueState(
      pending:
          state.pending.where((m) => !shouldDrop(m)).toList(growable: false),
      conflicts:
          state.conflicts.where((m) => !shouldDrop(m)).toList(growable: false),
    );
    await _persist();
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
    await _persist();
  }

  /// Attempts every pending mutation once, in queue order (oldest first), so an earlier
  /// change to the same record is applied — and can be conflict-detected against — before a
  /// later one. Safe to call repeatedly (e.g. on every connectivity-restored event); a second
  /// call while one is already running schedules another pass.
  ///
  /// When auth is configured, only entries stamped for the current user run.
  /// Null-owner legacy rows are dropped on load / sign-out and are never flushed.
  Future<void> flush({String? onlyUserId}) async {
    final effectiveUserId = onlyUserId ?? _currentUserId?.call();
    if (_currentUserId != null && effectiveUserId == null) return;
    if (_flushing) {
      _flushRequested = true;
      _nextFlushUserId = effectiveUserId;
      return;
    }
    _flushing = true;
    try {
      var userId = effectiveUserId;
      do {
        _flushRequested = false;
        await _flushOnce(userId);
        if (!mounted || !_flushRequested) break;
        userId = _currentUserId == null ? _nextFlushUserId : _currentUserId();
      } while (_currentUserId == null || userId != null);
    } finally {
      _flushing = false;
      _nextFlushUserId = null;
    }
  }

  Future<void> _flushOnce(String? effectiveUserId) async {
    await _loaded;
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
    await _persist();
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
