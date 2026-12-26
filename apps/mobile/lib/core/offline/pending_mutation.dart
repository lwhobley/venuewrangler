/// A queued write that could not reach Supabase yet. `kind` identifies which feature's
/// handler should apply it (see `OfflineQueueController`'s handler registry) — this file
/// stays feature-agnostic on purpose, so the queue itself doesn't need to know what a
/// "task status update" or "checklist response" is.
class PendingMutation {
  const PendingMutation({
    required this.id,
    required this.kind,
    required this.payload,
    required this.createdAt,
    this.attemptCount = 0,
    this.userId,
    this.conflictReason,
    this.dependsOn,
  });

  final String id;
  final String kind;
  final Map<String, dynamic> payload;
  final DateTime createdAt;
  final int attemptCount;

  /// Owner who queued this write. Flush only replays entries matching the
  /// currently signed-in user so a shared tablet can't apply user A's queued
  /// writes as user B. Null = legacy entry written before this field existed.
  final String? userId;

  /// A definitive conflict remains in the persisted queue until a user resolves it.
  final String? conflictReason;

  /// Id of another queued mutation that must be applied before this one (an evidence photo
  /// needs its incident to exist). While that one is still pending, flush does not attempt
  /// this one, so the server's rejection cannot use up its attempts.
  final String? dependsOn;

  bool get isConflict => conflictReason != null;

  PendingMutation withIncrementedAttempt() => PendingMutation(
        id: id,
        kind: kind,
        payload: payload,
        createdAt: createdAt,
        attemptCount: attemptCount + 1,
        userId: userId,
        conflictReason: conflictReason,
        dependsOn: dependsOn,
      );

  PendingMutation withConflict(String? reason) => PendingMutation(
        id: id,
        kind: kind,
        payload: payload,
        createdAt: createdAt,
        attemptCount: attemptCount,
        userId: userId,
        conflictReason:
            reason ?? 'This change needs your review before it can sync.',
        dependsOn: dependsOn,
      );

  /// The further along of two copies of the same change, held by two browser tabs: a conflict
  /// stays a conflict until someone resolves it (which removes it), and attempts only go up.
  PendingMutation mergedWith(PendingMutation other) {
    final attempts =
        attemptCount > other.attemptCount ? attemptCount : other.attemptCount;
    final reason = conflictReason ?? other.conflictReason;
    if (attempts == attemptCount && reason == conflictReason) return this;
    return PendingMutation(
      id: id,
      kind: kind,
      payload: payload,
      createdAt: createdAt,
      attemptCount: attempts,
      userId: userId,
      conflictReason: reason,
      dependsOn: dependsOn,
    );
  }

  Map<String, dynamic> toJson() => {
        'id': id,
        'kind': kind,
        'payload': payload,
        'created_at': createdAt.toIso8601String(),
        'attempt_count': attemptCount,
        if (userId != null) 'user_id': userId,
        if (conflictReason != null) 'conflict_reason': conflictReason,
        if (dependsOn != null) 'depends_on': dependsOn,
      };

  factory PendingMutation.fromJson(Map<String, dynamic> json) =>
      PendingMutation(
        id: json['id'] as String,
        kind: json['kind'] as String,
        payload: Map<String, dynamic>.from(json['payload'] as Map),
        createdAt: DateTime.parse(json['created_at'] as String),
        attemptCount: json['attempt_count'] as int? ?? 0,
        userId: json['user_id'] as String?,
        conflictReason: json['conflict_reason'] as String?,
        dependsOn: json['depends_on'] as String?,
      );
}

/// What happened when a handler tried to apply a queued mutation.
enum MutationOutcome {
  /// Applied successfully; remove it from the queue.
  applied,

  /// Someone else changed the same record first (detected via an optimistic-concurrency
  /// check, e.g. an `updated_at` that no longer matches what the mutation was queued
  /// against). Per the migration plan's hard requirement, this must never be resolved by
  /// silently overwriting their change — it is removed from the retry queue and surfaced to
  /// the user instead (see `OfflineQueueController.conflicts`).
  conflict,

  /// A transient failure (still offline, a 5xx, a timeout). Stays in the queue and is
  /// retried on the next flush, up to [PendingMutation.attemptCount]'s caller-defined limit.
  retryableFailure,
}

class MutationResult {
  const MutationResult(this.outcome, {this.message});

  final MutationOutcome outcome;
  final String? message;
}

typedef MutationHandler = Future<MutationResult> Function(
  Map<String, dynamic> payload,
);
