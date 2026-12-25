import 'dart:async';

import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:supabase_flutter/supabase_flutter.dart';

import '../../../core/auth/auth_providers.dart';
import '../../../core/network/supabase_providers.dart';
import '../../../core/offline/pending_mutation.dart';
import '../data/checklists_repository.dart';
import '../domain/checklist_item_check.dart';
import '../domain/checklist_template.dart';
import '../domain/item_result.dart';

final checklistsRepositoryProvider = Provider<ChecklistsRepository>((ref) {
  final client = ref.watch(supabaseClientProvider);
  return SupabaseChecklistsRepository(client);
});

final checklistTemplatesForVenueProvider = FutureProvider.autoDispose
    .family<List<ChecklistTemplate>, String>((ref, venueId) {
  return ref
      .watch(checklistsRepositoryProvider)
      .fetchTemplatesForVenue(venueId);
});

final checklistItemsForTemplateProvider = FutureProvider.autoDispose
    .family<List<ChecklistTemplateItem>, String>((ref, templateId) {
  return ref
      .watch(checklistsRepositoryProvider)
      .fetchItemsForTemplate(templateId);
});

final checklistBusinessDateProvider =
    FutureProvider.autoDispose.family<String, String>((ref, templateId) async {
  final repo = ref.watch(checklistsRepositoryProvider);
  var checking = false;
  var disposed = false;
  Timer? timer;
  // Registered before the await: once the provider is disposed, onDispose throws, and a timer
  // started after that could never be cancelled.
  ref.onDispose(() {
    disposed = true;
    timer?.cancel();
  });
  final date = await repo.fetchBusinessDate(templateId);
  if (disposed) return date;
  timer = Timer.periodic(const Duration(minutes: 1), (_) async {
    if (checking || disposed) return;
    checking = true;
    try {
      final current = await repo.fetchBusinessDate(templateId);
      if (!disposed && current != date) ref.invalidateSelf();
    } catch (_) {
      // Keep the current date and retry at the next tick.
    } finally {
      checking = false;
    }
  });
  return date;
});

/// Today's live checks on one checklist that apply to the signed-in user, keyed by item id:
/// shared checks everyone at the venue sees, plus the user's own per-person checks. Updates in
/// real time as anyone ticks or unticks an item on any device.
final checklistLiveChecksProvider = StreamProvider.autoDispose.family<
    Map<String, ChecklistItemCheck>,
    ({String templateId, String date})>((ref, key) {
  final repo = ref.watch(checklistsRepositoryProvider);
  final userId = ref.watch(currentUserIdProvider);
  final templateId = key.templateId;
  return repo.streamChecks(templateId, key.date).map(
        (checks) => checksForUser(
          checks,
          templateId: templateId,
          userId: userId,
        ),
      );
});

/// Display names of the people who ticked items, for "checked by" labels. Keyed by a sorted,
/// comma-joined id list so the same set of people is fetched once.
final checklistCheckerNamesProvider = FutureProvider.autoDispose
    .family<Map<String, String>, String>((ref, sortedIds) {
  final ids = sortedIds.isEmpty ? <String>{} : sortedIds.split(',').toSet();
  return ref.watch(checklistsRepositoryProvider).fetchDisplayNames(ids);
});

/// Mutation kind for a checklist completion submitted while offline. Payload: `completionId`
/// (client-generated, carried through for idempotency — see
/// ChecklistsRepository.submitCompletion), `templateId`, `itemResults` (list of
/// ItemResult.toJson()), `notes`.
///
/// Unlike tasks' status-update mutation, this is an INSERT of a brand-new record, so there is
/// nothing to conflict with — the handler just retries until it succeeds (or is denied
/// outright, e.g. the user lost venue membership in the meantime, which surfaces as a
/// conflict since no retry would ever let it succeed).
const String kChecklistCompletionSubmitMutationKind =
    'checklist_completion_submit';

PendingMutation buildChecklistCompletionMutation({
  required String completionId,
  required String templateId,
  required List<ItemResult> itemResults,
  String? notes,
  String? businessDate,
  String? userId,
}) {
  return PendingMutation(
    id: completionId,
    kind: kChecklistCompletionSubmitMutationKind,
    createdAt: DateTime.now(),
    userId: userId,
    payload: {
      'completionId': completionId,
      'templateId': templateId,
      if (businessDate != null) 'businessDate': businessDate,
      'itemResults': itemResults.map((r) => r.toJson()).toList(),
      if (notes != null) 'notes': notes,
    },
  );
}

final checklistMutationHandlersProvider =
    Provider<Map<String, MutationHandler>>((ref) {
  final repo = ref.watch(checklistsRepositoryProvider);

  Future<MutationResult> handleCompletionSubmit(
    Map<String, dynamic> payload,
  ) async {
    final itemResultsJson = payload['itemResults'] as List<dynamic>;
    try {
      await repo.submitCompletion(
        completionId: payload['completionId'] as String,
        templateId: payload['templateId'] as String,
        itemResults: itemResultsJson
            .map((entry) => ItemResult.fromJson(entry as Map<String, dynamic>))
            .toList(),
        notes: payload['notes'] as String?,
        businessDate: payload['businessDate'] as String?,
      );
      return const MutationResult(MutationOutcome.applied);
    } on PostgrestException catch (error) {
      if (error.code == '42501') {
        return const MutationResult(
          MutationOutcome.conflict,
          message: 'You no longer have permission to submit this checklist.',
        );
      }
      rethrow; // network/5xx-shaped failures are retried by the queue controller.
    }
  }

  return {kChecklistCompletionSubmitMutationKind: handleCompletionSubmit};
});
