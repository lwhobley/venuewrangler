# core/offline

Implemented: a feature-agnostic offline mutation queue.

- `pending_mutation.dart` — the queued-write data shape and `MutationOutcome`
  (applied/conflict/retryableFailure).
- `offline_queue_store.dart` — queue persistence across app restarts. Production uses
  `flutter_secure_storage`; native installs migrate any existing plaintext JSON queue and its
  backup into secure storage before removing those files. The file store remains available for
  isolated tests and migration compatibility.
- `offline_queue_controller.dart` — the retry/conflict-surfacing state machine. A mutation is
  retried up to `kMaxMutationAttempts` times; past that, or on an explicit conflict from its
  handler, it moves to `OfflineQueueState.conflicts` and is **never retried automatically
  again** — per the migration plan's "never silently overwrite a manager's changes"
  requirement, a conflict is something a person resolves, not something the queue guesses at.
- `offline_queue_connectivity.dart` — flushes the queue at app startup, on reconnect, on
  sign-in, when the app returns to the foreground, and on a backoff timer while the signed-in
  user still has pending writes.
- `offline_queue_providers.dart` — the Riverpod wiring. `offlineQueueHandlersProvider` starts
  empty and is overridden in `app/bootstrap.dart` with the merged handler map from every
  feature that queues mutations, so this folder never imports a feature package directly.

Ownership: the queue is shared by everyone who signs in on a device, so every entry is stamped
with its owner (`PendingMutation.userId`). `flush` only runs the current user's entries;
`OfflineQueueState.forUser` / `userOfflineQueueProvider` are the only way a screen should read
the queue; and `dismissConflict` ignores entries owned by someone else. Sign-out buttons
(`confirmAndSignOut` in `core/auth/sign_out_service.dart`) try to send what is waiting, ask before
deleting what could not be sent, then prune only that user's entries via `clearAll(forUserId:)`.
When the server ends the session (or the app lock does), nothing is deleted: the entries wait for
their owner's next sign-in on this device. Legacy entries with no owner are never shown or replayed.

Browser tabs: each tab has its own controller over the same stored queue. The controller merges
with the store before every save and before sending: it takes in what another tab added, drops what
another tab finished with, and keeps the further along of two copies, so a recorded conflict is
never undone. One tab sends at a time (`whileSending`), so a change is not sent twice; a tab stuck
for over a minute loses its turn, so handlers still have to be safe to repeat.

A store that cannot be read is never saved over. Until it can be, new work stays in memory,
`enqueue` returns false and the person is told to keep the app open. `OfflineQueueState.storeBehind`
keeps the retry timer going until storage works again.

Consumers, each registering its own `MutationHandler`(s) into `offlineQueueHandlersProvider`
(merged in `app/bootstrap.dart`) rather than this folder growing feature-specific branches:

- `features/tasks` — status toggles (immediate online try, queue on a transport failure, the
  task's `updated_at` as the optimistic-concurrency token).
- `features/checklists` — checklist completions.
- `features/incidents` — incident reports (client-generated id, so retries are idempotent).
- `features/media` — incident-evidence photo uploads (metadata is stripped before upload and
  the cached local copy is deleted once stored).
