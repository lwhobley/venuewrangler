import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:go_router/go_router.dart';
import 'package:supabase_flutter/supabase_flutter.dart';
import 'package:uuid/uuid.dart';

import '../../../core/auth/auth_providers.dart';
import '../../../core/errors/edit_conflict.dart';
import '../../../core/errors/transport_failure.dart';
import '../../../core/offline/offline_queue_controller.dart';
import '../../../core/offline/offline_queue_providers.dart';
import '../application/checklists_providers.dart';
import '../domain/checklist_item_check.dart';
import '../domain/item_result.dart';

const _uuid = Uuid();

/// Today's checklist, live: ticking an item saves it straight away and it appears on every
/// device at the venue (or, on a per-person checklist, only for the person who ticked it).
/// Each ticked item shows who ticked it and when.
///
/// Submit still records a sign-off snapshot of the checklist. That submission is
/// offline-writable: a failed online submission is queued (core/offline) and retried on
/// reconnect, using a client-generated completion id so the retry is idempotent (see
/// ChecklistsRepository.submitCompletion). Ticking items needs a connection, since other
/// people rely on seeing them.
class ChecklistCompletionScreen extends ConsumerStatefulWidget {
  const ChecklistCompletionScreen({
    super.key,
    required this.templateId,
    this.title,
    this.perPerson = false,
  });

  final String templateId;
  final String? title;

  /// Only changes the explanatory banner; the server decides whose checks are whose.
  final bool perPerson;

  @override
  ConsumerState<ChecklistCompletionScreen> createState() =>
      _ChecklistCompletionScreenState();
}

class _ChecklistCompletionScreenState
    extends ConsumerState<ChecklistCompletionScreen> {
  /// Optimistic edits until the write fails or a current snapshot supersedes it.
  final Map<String, bool> _pending = {};
  final _writing = <String>{};
  bool _submitting = false;

  String? _activeDay;
  int _generation = 0;

  Map<String, ChecklistItemCheck> _live(String day) =>
      ref
          .read(
            checklistLiveChecksProvider(
              (templateId: widget.templateId, date: day),
            ),
          )
          .valueOrNull ??
      const {};

  bool _isChecked(String itemId, Map<String, ChecklistItemCheck> live) =>
      _pending[itemId] ?? live.containsKey(itemId);

  Future<void> _toggle(String itemId, bool checked) async {
    final date = ref.read(checklistBusinessDateProvider(widget.templateId));
    final businessDate = date.valueOrNull;
    final generation = _generation;
    if (_submitting ||
        _writing.contains(itemId) ||
        date.isLoading ||
        date.hasError ||
        businessDate == null ||
        businessDate != _activeDay) {
      return;
    }
    setState(() {
      _writing.add(itemId);
      _pending[itemId] = checked;
    });
    try {
      await ref.read(checklistsRepositoryProvider).setItemChecked(
            itemId: itemId,
            businessDate: businessDate,
            checked: checked,
          );
      if (!mounted || generation != _generation) return;
      if (_live(businessDate).containsKey(itemId) == checked) {
        _pending.remove(itemId);
      } else {
        // A second device can reverse our write before its echo is delivered.
        // Discard reads started before the acknowledgement. The new snapshot
        // wins even if it disagrees. Keep the saved edit if we go offline.
        ref.invalidate(
          checklistLiveChecksProvider(
            (templateId: widget.templateId, date: businessDate),
          ),
        );
      }
    } on PostgrestException catch (error) {
      if (!mounted || generation != _generation) return;
      if (isEditConflict(error.code)) {
        ref.invalidate(checklistBusinessDateProvider(widget.templateId));
        setState(() => _pending.clear());
        ScaffoldMessenger.of(context).showSnackBar(
          const SnackBar(
            content: Text('A new business day started. Check the item again.'),
          ),
        );
      } else {
        _showToggleFailure(itemId);
      }
    } catch (_) {
      if (mounted && generation == _generation) _showToggleFailure(itemId);
    } finally {
      if (mounted && generation == _generation) {
        setState(() => _writing.remove(itemId));
      }
    }
  }

  void _showToggleFailure(String itemId) {
    setState(() => _pending.remove(itemId));
    ScaffoldMessenger.of(context).showSnackBar(
      const SnackBar(
        content: Text(
          "Couldn't save that checkmark. Check your connection and try again.",
        ),
      ),
    );
  }

  String _checkedByLine(
    ChecklistItemCheck check,
    Map<String, String> names,
  ) {
    final who = check.checkedBy == null
        ? null
        : check.checkedBy == ref.read(currentUserIdProvider)
            ? 'you'
            : names[check.checkedBy];
    final time = TimeOfDay.fromDateTime(check.checkedAt).format(context);
    return who == null ? 'Checked at $time' : 'Checked by $who at $time';
  }

  @override
  Widget build(BuildContext context) {
    final itemsAsync =
        ref.watch(checklistItemsForTemplateProvider(widget.templateId));
    final dateAsync =
        ref.watch(checklistBusinessDateProvider(widget.templateId));
    final day = dateAsync.valueOrNull;
    // Never carry an optimistic check or a late write across a business day.
    if (day != _activeDay) {
      _activeDay = day;
      _generation++;
      _pending.clear();
      _writing.clear();
    }
    final provider = day == null
        ? null
        : checklistLiveChecksProvider(
            (templateId: widget.templateId, date: day),
          );
    final liveAsync = provider == null ? null : ref.watch(provider);
    final live = liveAsync?.valueOrNull ?? const <String, ChecklistItemCheck>{};
    final checksLoading =
        dateAsync.isLoading || (liveAsync?.isLoading ?? false);
    // Keep a known snapshot usable offline, but only within the same day.
    final checksReady = day != null &&
        liveAsync?.hasValue == true &&
        !checksLoading &&
        !dateAsync.hasError;
    if (provider != null) {
      ref.listen(provider, (_, next) {
        if (day != _activeDay ||
            next.isLoading ||
            next.hasError ||
            !next.hasValue ||
            _pending.isEmpty) {
          return;
        }
        setState(() => _pending.removeWhere((id, _) => !_writing.contains(id)));
      });
    }
    final checkerIds = (live.values
            .map((c) => c.checkedBy)
            .whereType<String>()
            .toSet()
            .toList()
          ..sort())
        .join(',');
    final names =
        ref.watch(checklistCheckerNamesProvider(checkerIds)).valueOrNull ??
            const <String, String>{};

    return Scaffold(
      appBar: AppBar(
        title: Text(widget.title ?? 'Checklist'),
      ),
      body: itemsAsync.when(
        loading: () => const Center(child: CircularProgressIndicator()),
        error: (error, _) => Center(
          child: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              const Text('Could not load this checklist.'),
              const SizedBox(height: 12),
              OutlinedButton(
                onPressed: () => ref.invalidate(
                  checklistItemsForTemplateProvider(widget.templateId),
                ),
                child: const Text('Retry'),
              ),
            ],
          ),
        ),
        data: (items) {
          if (items.isEmpty) {
            return const Center(
              child: Text('This checklist has no items yet.'),
            );
          }
          final done = items.where((i) => _isChecked(i.id, live)).length;
          return ListView(
            children: [
              ListTile(
                leading: Icon(
                  widget.perPerson
                      ? Icons.person_outline
                      : Icons.groups_outlined,
                ),
                title: Text('$done of ${items.length} done today'),
                subtitle: Text(
                  liveAsync?.hasError == true
                      ? 'Live updates are unavailable right now.'
                      : widget.perPerson
                          ? 'Everyone ticks this checklist for themselves.'
                          : 'Shared with everyone at the venue: checkmarks update live on every device.',
                ),
              ),
              const Divider(height: 1),
              for (final item in items)
                CheckboxListTile(
                  title: Text(item.label),
                  subtitle: _pending.containsKey(item.id)
                      ? null
                      : switch (live[item.id]) {
                          final check? => Text(_checkedByLine(check, names)),
                          null => null,
                        },
                  value: _isChecked(item.id, live),
                  onChanged:
                      !checksReady || _submitting || _writing.contains(item.id)
                          ? null
                          : (checked) => _toggle(item.id, checked ?? false),
                ),
              if (!checksReady)
                Padding(
                  padding: const EdgeInsets.fromLTRB(16, 16, 16, 0),
                  child: checksLoading
                      ? const Text(
                          "Loading today's checkmarks. You can submit once "
                          'they appear.',
                        )
                      : Row(
                          children: [
                            const Expanded(
                              child: Text(
                                "Couldn't load today's checkmarks, so this "
                                "checklist can't be submitted yet.",
                              ),
                            ),
                            const SizedBox(width: 12),
                            OutlinedButton(
                              onPressed: () {
                                ref.invalidate(
                                  checklistBusinessDateProvider(
                                    widget.templateId,
                                  ),
                                );
                                if (provider != null) ref.invalidate(provider);
                              },
                              child: const Text('Retry'),
                            ),
                          ],
                        ),
                ),
              Padding(
                padding: const EdgeInsets.all(16),
                child: FilledButton(
                  onPressed: _submitting || !checksReady || _writing.isNotEmpty
                      ? null
                      : () => _submit(items.map((i) => i.id), day),
                  child: _submitting
                      ? const SizedBox(
                          height: 20,
                          width: 20,
                          child: CircularProgressIndicator(strokeWidth: 2),
                        )
                      : const Text('Submit'),
                ),
              ),
            ],
          );
        },
      ),
    );
  }

  Future<void> _submit(Iterable<String> itemIds, String day) async {
    if (_submitting || _writing.isNotEmpty || day != _activeDay) return;
    setState(() => _submitting = true);

    // Captured while mounted: if the screen is closed mid-submit, `ref` throws and the
    // sign-off would not be queued.
    final container = ProviderScope.containerOf(context, listen: false);
    final completionId = _uuid.v4();
    final live = _live(day);
    final itemResults = [
      for (final itemId in itemIds)
        ItemResult(itemId: itemId, checked: _isChecked(itemId, live)),
    ];

    try {
      await ref.read(checklistsRepositoryProvider).submitCompletion(
            completionId: completionId,
            templateId: widget.templateId,
            itemResults: itemResults,
            businessDate: day,
          );
      if (!mounted) return;
      context.pop();
    } catch (error) {
      if (error is PostgrestException && error.code == '42501') {
        if (!mounted) return;
        setState(() => _submitting = false);
        ScaffoldMessenger.of(context).showSnackBar(
          const SnackBar(
            content:
                Text("You don't have permission to submit this checklist."),
          ),
        );
        return;
      }
      if (!isTransportFailure(error)) {
        // A deterministic rejection would never succeed on retry, so do not queue it.
        if (!mounted) return;
        setState(() => _submitting = false);
        ScaffoldMessenger.of(context).showSnackBar(
          const SnackBar(
            content: Text("Couldn't submit this checklist. Please try again."),
          ),
        );
        return;
      }
      await _queueOffline(container, completionId, itemResults, day);
    }
  }

  Future<void> _queueOffline(
    ProviderContainer container,
    String completionId,
    List<ItemResult> itemResults,
    String day,
  ) async {
    final mutation = buildChecklistCompletionMutation(
      completionId: completionId,
      templateId: widget.templateId,
      itemResults: itemResults,
      businessDate: day,
    );
    final saved = await container
        .read(offlineQueueControllerProvider.notifier)
        .enqueue(mutation);

    if (!mounted) return;
    ScaffoldMessenger.of(context).showSnackBar(
      SnackBar(content: Text(queuedOfflineMessage(saved: saved))),
    );
    context.pop();
  }
}
