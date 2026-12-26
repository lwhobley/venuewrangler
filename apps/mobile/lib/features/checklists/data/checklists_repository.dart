import 'package:supabase_flutter/supabase_flutter.dart';

import '../../../core/network/paged_rows.dart';
import '../../../core/network/watch_rows.dart';
import '../domain/checklist_item_check.dart';
import '../domain/checklist_template.dart';
import '../domain/item_result.dart';

/// As with the other Phase 2 repositories, RLS is the actual authority (see
/// supabase/migrations/20261002154143_checklists_schema.sql) — this class does not duplicate
/// role checks.
abstract interface class ChecklistsRepository {
  Future<List<ChecklistTemplate>> fetchTemplatesForVenue(String venueId);

  Future<List<ChecklistTemplateItem>> fetchItemsForTemplate(String templateId);

  /// Idempotent: safe to call more than once with the same [completionId] (e.g. a retry from
  /// the offline queue after a connection dropped before the first attempt's response
  /// arrived). Deliberately NOT implemented as an upsert: `checklist_completions` only allows
  /// a manager to UPDATE an existing row (a completion is meant to be immutable to whoever
  /// submitted it — see the schema migration), so an upsert's conflict path would be denied
  /// for the common case of a staff member retrying their own submission. Instead, a plain
  /// insert that hits a duplicate key (the row already exists from an earlier attempt that
  /// actually succeeded) is treated as success rather than an error.
  Future<void> submitCompletion({
    required String completionId,
    required String templateId,
    required List<ItemResult> itemResults,
    String? businessDate,
    String? notes,
  });

  /// The business day (venue-local, `yyyy-MM-dd`) that [templateId]'s live checks are
  /// currently recorded under. Closing work after midnight counts toward the night before.
  Future<String> fetchBusinessDate(String templateId);

  /// All visible checks for one template and business day.
  Stream<List<ChecklistItemCheck>> streamChecks(
    String templateId,
    String businessDate,
  );

  /// Ticks or unticks one item for today, for everyone (shared checklist) or for the caller
  /// only (per-person checklist). Idempotent.
  Future<void> setItemChecked({
    required String itemId,
    required String businessDate,
    required bool checked,
  });

  /// Display names for the given user ids, for "checked by" labels. Missing ids are left out.
  Future<Map<String, String>> fetchDisplayNames(Set<String> userIds);
}

class SupabaseChecklistsRepository implements ChecklistsRepository {
  const SupabaseChecklistsRepository(this._client);

  final SupabaseClient _client;

  @override
  Future<List<ChecklistTemplate>> fetchTemplatesForVenue(String venueId) async {
    final rows = await fetchAllRows(
      (from, to) => _client
          .from('checklist_templates')
          .select()
          .eq('venue_id', venueId)
          .order('title', ascending: true)
          .order('id')
          .range(from, to),
    );

    return rows.map(ChecklistTemplate.fromJson).toList(growable: false);
  }

  @override
  Future<List<ChecklistTemplateItem>> fetchItemsForTemplate(
    String templateId,
  ) async {
    final rows = await fetchAllRows(
      (from, to) => _client
          .from('checklist_template_items')
          .select()
          .eq('template_id', templateId)
          .order('position', ascending: true)
          .order('id')
          .range(from, to),
    );

    return rows.map(ChecklistTemplateItem.fromJson).toList(growable: false);
  }

  @override
  Future<void> submitCompletion({
    required String completionId,
    required String templateId,
    required List<ItemResult> itemResults,
    String? businessDate,
    String? notes,
  }) async {
    try {
      await _client.from('checklist_completions').insert({
        'id': completionId,
        'template_id': templateId,
        if (businessDate != null) 'business_date': businessDate,
        'item_results': itemResults.map((r) => r.toJson()).toList(),
        if (notes != null) 'notes': notes,
      });
    } on PostgrestException catch (error) {
      if (error.code == '23505') {
        return; // already submitted by an earlier retry; done.
      }
      rethrow;
    }
  }

  @override
  Future<String> fetchBusinessDate(String templateId) async {
    final date = await _client.rpc(
      'checklist_business_date',
      params: {'p_template_id': templateId},
    );
    return date as String;
  }

  @override
  Stream<List<ChecklistItemCheck>> streamChecks(
    String templateId,
    String businessDate,
  ) {
    return watchRows(
      _client,
      table: 'checklist_item_checks',
      column: 'template_id',
      value: templateId,
      load: () async {
        final rows = await fetchAllRows(
          (from, to) => _client
              .from('checklist_item_checks')
              .select()
              .eq('template_id', templateId)
              .eq('business_date', businessDate)
              .order('id')
              .range(from, to),
        );
        return rows.map(ChecklistItemCheck.fromJson).toList();
      },
    );
  }

  @override
  Future<void> setItemChecked({
    required String itemId,
    required String businessDate,
    required bool checked,
  }) async {
    await _client.rpc(
      'set_checklist_item_check_for_date',
      params: {
        'p_item_id': itemId,
        'p_checked': checked,
        'p_business_date': businessDate,
      },
    );
  }

  @override
  Future<Map<String, String>> fetchDisplayNames(Set<String> userIds) async {
    if (userIds.isEmpty) return const {};
    final rows = await _client
        .from('profiles')
        .select('id, display_name')
        .inFilter('id', userIds.toList());
    return {
      for (final row in rows)
        if ((row['display_name'] as String?)?.trim().isNotEmpty ?? false)
          row['id'] as String: (row['display_name'] as String).trim(),
    };
  }
}
