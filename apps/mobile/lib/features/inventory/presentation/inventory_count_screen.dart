import 'package:uuid/uuid.dart';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:supabase_flutter/supabase_flutter.dart';
import '../../../core/auth/auth_providers.dart';
import '../../../core/platform/unsaved_work.dart';
import '../../../core/theme/ops_colors.dart';
import '../../../core/widgets/status_chip.dart';
import '../../venues/application/venues_providers.dart';
import '../application/inventory_providers.dart';
import '../domain/bottle_count.dart';
import '../domain/inventory_v2.dart';
import 'bottle_count_screen.dart';
import 'bottle_photo_screen.dart';
import 'inventory_widgets.dart';

Future<void> startInventoryCount(
  BuildContext context,
  WidgetRef ref,
  InventoryScope scope,
) async {
  final snapshot = ref.read(inventorySnapshotProvider(scope)).valueOrNull;
  if (snapshot == null) return;
  await showDialog<void>(
    context: context,
    builder: (_) => _StartCount(scope: scope, snapshot: snapshot),
  );
}

class _StartCount extends ConsumerStatefulWidget {
  const _StartCount({required this.scope, required this.snapshot});
  final InventoryScope scope;
  final InventorySnapshot snapshot;
  @override
  ConsumerState<_StartCount> createState() => _StartCountState();
}

class _StartCountState extends ConsumerState<_StartCount> {
  String type = 'full';
  String? area, category, subcategory, error;
  bool busy = false;
  final notes = TextEditingController();
  late final String? userId;
  @override
  void initState() {
    super.initState();
    userId = ref.read(currentUserIdProvider);
  }

  @override
  void dispose() {
    notes.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) => AlertDialog(
        title: const Text('Start physical count'),
        content: SizedBox(
          width: 480,
          child: SingleChildScrollView(
            child: Column(
              mainAxisSize: MainAxisSize.min,
              children: [
                SegmentedButton<String>(
                  segments: const [
                    ButtonSegment(value: 'full', label: Text('Full count')),
                    ButtonSegment(
                      value: 'partial',
                      label: Text('Partial count'),
                    ),
                  ],
                  selected: {
                    type,
                  },
                  onSelectionChanged:
                      busy ? null : (v) => setState(() => type = v.single),
                ),
                const SizedBox(height: 16),
                Text(
                  type == 'full'
                      ? 'Count every stock position in the selected scope.'
                      : 'Count only what you enter. Blank positions keep their current stock.',
                ),
                const SizedBox(height: 16),
                _choice(
                  'Area',
                  area,
                  widget.snapshot.areas
                      .where((a) => a.active)
                      .map((a) => (a.id, a.name))
                      .toList(),
                  (v) => setState(() => area = v),
                ),
                const SizedBox(height: 12),
                _choice(
                  'Category',
                  category,
                  widget.snapshot.categories
                      .where((a) => a.active)
                      .map((a) => (a.id, a.name))
                      .toList(),
                  (v) => setState(() {
                    category = v;
                    subcategory = null;
                  }),
                ),
                const SizedBox(height: 12),
                _choice(
                  'Subcategory',
                  subcategory,
                  widget.snapshot.subcategories
                      .where(
                        (a) =>
                            a.active &&
                            (category == null || a.parentId == category),
                      )
                      .map((a) => (a.id, a.name))
                      .toList(),
                  (v) => setState(() => subcategory = v),
                ),
                const SizedBox(height: 12),
                TextField(
                  controller: notes,
                  decoration:
                      const InputDecoration(labelText: 'Notes (optional)'),
                  maxLines: 2,
                ),
                if (error != null)
                  Padding(
                    padding: const EdgeInsets.only(top: 12),
                    child: Text(
                      error!,
                      style: TextStyle(
                        color: Theme.of(context).colorScheme.error,
                      ),
                    ),
                  ),
              ],
            ),
          ),
        ),
        actions: [
          TextButton(
            onPressed: busy ? null : () => Navigator.pop(context),
            child: const Text('Cancel'),
          ),
          FilledButton(
            onPressed: busy ? null : _start,
            child: Text(busy ? 'Starting…' : 'Start count'),
          ),
        ],
      );
  Widget _choice(
    String label,
    String? value,
    List<(String, String)> options,
    ValueChanged<String?> changed,
  ) =>
      DropdownButtonFormField<String>(
        key: ValueKey('$label:$value'),
        initialValue: value,
        isExpanded: true,
        decoration: InputDecoration(labelText: label),
        items: [
          const DropdownMenuItem<String>(value: null, child: Text('All')),
          for (final o in options)
            DropdownMenuItem(value: o.$1, child: Text(o.$2)),
        ],
        onChanged: busy ? null : changed,
      );
  final _countRequestId = const Uuid().v4();

  Future<void> _start() async {
    setState(() {
      busy = true;
      error = null;
    });
    try {
      assertInventoryScope(ref, widget.scope, userId);
      final id = await ref.read(inventoryRepositoryProvider).startCount(
            widget.scope.venueId,
            requestId: _countRequestId,
            type: type,
            areaId: area,
            categoryId: category,
            subcategoryId: subcategory,
            notes: notes.text.trim(),
          );
      if (!mounted) return;
      refreshInventory(ref, widget.scope);
      final count = InventoryCount.fromJson({
        'id': id,
        'status': 'draft',
        'count_type': type,
        'area_id': area,
        'category_id': category,
        'started_at': DateTime.now().toIso8601String(),
      });
      final navigator = Navigator.of(context);
      navigator.pop();
      navigator.push(
        MaterialPageRoute<void>(
          builder: (_) =>
              InventoryCountScreen(scope: widget.scope, count: count),
        ),
      );
    } catch (e) {
      if (mounted) setState(() => error = inventoryError(e));
    } finally {
      if (mounted) setState(() => busy = false);
    }
  }
}

class InventoryCountScreen extends ConsumerStatefulWidget {
  const InventoryCountScreen({
    super.key,
    required this.scope,
    required this.count,
  });
  final InventoryScope scope;
  final InventoryCount count;
  @override
  ConsumerState<InventoryCountScreen> createState() => _CountState();
}

class _CountState extends ConsumerState<InventoryCountScreen> {
  final controllers = <String, TextEditingController>{};

  /// The server value each row's field was last synced to. A field whose text still matches
  /// it has not been edited here, so it follows reloads and is never submitted.
  final baselines = <String, String>{};
  // Keep the revision of the value we actually edited. A background refresh
  // must never silently authorize replacing a different manager's draft.
  final revisions = <String, int>{};
  final focus = <String, FocusNode>{};

  /// Bottle-by-bottle counts made here. One stops applying as soon as a different number is
  /// typed over it, see [_bottles].
  final bottleCounts = <String, BottleCount>{};
  late InventoryCount savedCount = widget.count;
  late final String? userId;
  @override
  void initState() {
    super.initState();
    userId = ref.read(currentUserIdProvider);
  }

  bool busy = false, dirty = false;
  String? error, closed;
  @override
  void dispose() {
    setUnsavedWork(this, unsaved: false);
    for (final c in controllers.values) {
      c.dispose();
    }
    for (final n in focus.values) {
      n.dispose();
    }
    super.dispose();
  }

  String get status => closed ?? savedCount.status;
  bool get open => status == 'draft' || status == 'in_progress';

  /// Whether two count entries are the same quantity ("5" and the server's "5.0").
  bool _sameCount(String a, String b) {
    if (a.isEmpty || b.isEmpty) return a == b;
    try {
      return inventoryDecimal(a) == inventoryDecimal(b);
    } on FormatException {
      return a == b;
    }
  }

  /// The breakdown behind the number currently in a row's field, if there is one.
  BottleCount? _bottles(InventoryCountLine r) {
    final text = controllers[r.id]?.text.trim() ?? r.counted ?? '';
    for (final count in [bottleCounts[r.id], r.bottles]) {
      if (count != null && _sameCount(count.quantity, text)) return count;
    }
    return null;
  }

  static bool _wasRounded(String typed, BottleCount count) {
    try {
      return inventoryDecimal(typed.trim()) != inventoryDecimal(count.quantity);
    } on FormatException {
      return false;
    }
  }

  Future<void> _countBottles(InventoryCountLine r, {OpenBottle? add}) async {
    FocusScope.of(context).unfocus();
    final typed = controllers[r.id]?.text ?? r.counted ?? '';
    final initial = _bottles(r) ?? BottleCount.fromQuantity(typed);
    final result = await countBottles(
      context,
      venueId: widget.scope.venueId,
      snapshot: ref.read(inventorySnapshotProvider(widget.scope)).valueOrNull,
      line: r,
      initial: initial,
      add: add,
    );
    if (result == null || !mounted || !open) return;
    // Bottles are whole percents, so 2.995 opens as 3. Accepting that untouched is not a change.
    if (result == initial && _wasRounded(typed, initial)) return;
    setState(() {
      bottleCounts[r.id] = result;
      controllers[r.id]?.text = result.quantity;
      dirty = true;
    });
    // Saved straight away: a bar's worth of photos is too much to lose to a closed app.
    await _send([_value(r)], complete: false, saved: '${r.name} saved.');
  }

  Future<void> _photograph(List<InventoryCountLine> rows) async {
    FocusScope.of(context).unfocus();
    final result = await photographBottle(
      context,
      venueId: widget.scope.venueId,
      snapshot: ref.read(inventorySnapshotProvider(widget.scope)).valueOrNull,
      lines: rows,
    );
    if (result == null || !mounted) return;
    await _countBottles(result.line, add: result.bottle);
  }

  @override
  Widget build(BuildContext context) {
    final lines = ref.watch(inventoryCountLinesProvider(widget.count.id));
    final manager =
        ref.watch(canManageActiveVenueProvider).valueOrNull ?? false;
    final snapshot =
        ref.watch(inventorySnapshotProvider(widget.scope)).valueOrNull;
    savedCount =
        snapshot?.counts.where((c) => c.id == widget.count.id).firstOrNull ??
            widget.count;
    setUnsavedWork(this, unsaved: dirty && open);
    return PopScope(
      canPop: !(dirty && open) && !busy,
      onPopInvokedWithResult: (didPop, result) async {
        if (didPop || busy) return;
        if (await confirmInventory(
              context,
              'Leave unsaved count?',
              'Your saved progress stays available. Unsaved entries will be discarded.',
            ) &&
            mounted) {
          setState(() => dirty = false);
          if (context.mounted) Navigator.pop(context);
        }
      },
      child: Scaffold(
        appBar: AppBar(
          title: Text(
            open
                ? 'Physical count'
                : 'Count ${status == 'completed' ? 'summary' : 'history'}',
          ),
          actions: [
            if (open && manager)
              IconButton(
                tooltip: 'Cancel this count',
                icon: const Icon(Icons.close),
                onPressed: busy ? null : () => _cancel(),
              ),
          ],
        ),
        body: lines.when(
          loading: () => const Center(child: CircularProgressIndicator()),
          error: (_, __) => InventoryLoadError(
            retry: () => ref.invalidate(
              inventoryCountLinesProvider(widget.count.id),
            ),
          ),
          data: (rows) {
            var alreadySaved = false;
            for (final r in rows) {
              final saved = r.counted ?? '';
              final controller = controllers.putIfAbsent(r.id, () {
                baselines[r.id] = saved;
                revisions[r.id] = r.revision;
                return TextEditingController(text: saved);
              });
              final node = focus.putIfAbsent(r.id, FocusNode.new);
              // Follow the server for rows this device has not edited (and for every row once
              // the count is closed), but never under the cursor or from rows that are still
              // being reloaded.
              if (!lines.isLoading &&
                  r.revision >= revisions[r.id]! &&
                  (!open ||
                      (!node.hasFocus &&
                          bottleCounts[r.id] == null &&
                          _sameCount(
                            controller.text.trim(),
                            baselines[r.id]!,
                          )))) {
                if (!_sameCount(controller.text.trim(), saved)) {
                  controller.text = saved;
                }
                baselines[r.id] = saved;
                revisions[r.id] = r.revision;
              } else if (!lines.isLoading &&
                  r.revision > revisions[r.id]! &&
                  _sameCount(controller.text.trim(), saved) &&
                  (bottleCounts[r.id] == null ||
                      bottleCounts[r.id] == r.bottles)) {
                // Saved by this screen, whose answer was lost, or counted the same by someone
                // else. Either way there is nothing to choose between.
                baselines[r.id] = saved;
                revisions[r.id] = r.revision;
                alreadySaved = true;
              }
              // Once the server has a breakdown, its copy is the one to follow.
              if (!lines.isLoading && bottleCounts[r.id] == r.bottles) {
                bottleCounts.remove(r.id);
              }
            }
            if (alreadySaved) {
              WidgetsBinding.instance
                  .addPostFrameCallback((_) => _alreadySaved(rows));
            }
            final bottleRows =
                rows.where((r) => countsInBottles(r, snapshot)).toList();
            final counted = rows
                .where((r) => controllers[r.id]!.text.trim().isNotEmpty)
                .length;
            final knownVariance =
                rows.where((r) => r.variance != null && r.cost != null).fold(
                      BigInt.zero,
                      (v, r) => v + inventoryValue(r.variance, r.cost),
                    );
            return Column(
              children: [
                Container(
                  width: double.infinity,
                  padding: const EdgeInsets.all(16),
                  color: Theme.of(context).colorScheme.surfaceContainerLow,
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Text(
                        open
                            ? '$counted / ${rows.length} counted'
                            : status.toUpperCase(),
                        style: Theme.of(context).textTheme.titleLarge,
                      ),
                      const SizedBox(height: 8),
                      if (open)
                        LinearProgressIndicator(
                          value: rows.isEmpty ? 0 : counted / rows.length,
                        ),
                      const SizedBox(height: 8),
                      if (status == 'cancelled')
                        const Text(
                          'This count was cancelled. Entries were not applied to stock.',
                        ),
                      Text(
                        open
                            ? (widget.count.type == 'partial'
                                ? 'Partial count • blank rows stay unchanged'
                                : 'Full count • enter every location')
                            : 'Known variance value: ${inventoryMoney(knownVariance)}',
                      ),
                      if (open && manager && bottleRows.isNotEmpty) ...[
                        const SizedBox(height: 12),
                        FilledButton.tonalIcon(
                          onPressed:
                              busy ? null : () => _photograph(bottleRows),
                          icon: const Icon(Icons.photo_camera_outlined),
                          label: const Text('Photograph a bottle'),
                        ),
                      ],
                      if (!open &&
                          rows.any(
                            (r) =>
                                r.counted != null &&
                                (r.previous == null || r.cost == null),
                          ))
                        const Text(
                          'Some variance values are unknown because an opening quantity or cost was missing.',
                        ),
                      if (!open && savedCount.completedAt != null)
                        Text(
                          '${status == 'cancelled' ? 'Cancelled' : 'Completed'} ${MaterialLocalizations.of(context).formatFullDate(savedCount.completedAt!.toLocal())} at ${MaterialLocalizations.of(context).formatTimeOfDay(TimeOfDay.fromDateTime(savedCount.completedAt!.toLocal()))} • ${savedCount.completedByName ?? (savedCount.completedBy == null ? 'Former team member' : 'Team member')}',
                        ),
                      if (error != null)
                        Padding(
                          padding: const EdgeInsets.only(top: 8),
                          child: Text(
                            error!,
                            style: TextStyle(
                              color: Theme.of(context).colorScheme.error,
                            ),
                          ),
                        ),
                    ],
                  ),
                ),
                Expanded(
                  child: ListView.builder(
                    padding: const EdgeInsets.all(16),
                    itemCount: rows.length,
                    itemBuilder: (context, index) {
                      final r = rows[index];
                      return Padding(
                        padding: const EdgeInsets.only(bottom: 20),
                        child: LayoutBuilder(
                          builder: (context, size) {
                            final description = Column(
                              crossAxisAlignment: CrossAxisAlignment.start,
                              children: [
                                Text(
                                  r.location,
                                  style:
                                      Theme.of(context).textTheme.labelMedium,
                                ),
                                Text(
                                  r.name,
                                  style:
                                      Theme.of(context).textTheme.titleMedium,
                                ),
                                Text(
                                  '${r.size ?? ''}${r.size == null ? '' : ' • '}${r.unit}',
                                ),
                                Text(
                                  'Previous: ${r.previous ?? 'Unknown'}',
                                ),
                                if (open &&
                                    !busy &&
                                    !lines.isLoading &&
                                    r.revision > revisions[r.id]!) ...[
                                  Text(
                                    "Another save changed this row. Saved: ${r.counted ?? 'blank'}. Your entry: ${controllers[r.id]!.text.isEmpty ? 'blank' : controllers[r.id]!.text}.",
                                  ),
                                  Wrap(
                                    children: [
                                      TextButton(
                                        onPressed: () =>
                                            _resolve(r, keepMine: false),
                                        child: const Text('Use saved value'),
                                      ),
                                      TextButton(
                                        onPressed: () =>
                                            _resolve(r, keepMine: true),
                                        child: const Text('Keep my edit'),
                                      ),
                                    ],
                                  ),
                                ],
                                if (_bottles(r) case final bottles?)
                                  Text(bottles.summary),
                                if (open && manager && bottleRows.contains(r))
                                  TextButton.icon(
                                    onPressed:
                                        busy ? null : () => _countBottles(r),
                                    icon: const Icon(Icons.liquor_outlined),
                                    label: const Text('Count bottles'),
                                  ),
                                if (open && controllers[r.id]!.text.isEmpty)
                                  const Padding(
                                    padding: EdgeInsets.only(top: 6),
                                    child: StatusChip(
                                      label: 'Not counted',
                                      tone: Tone.neutral,
                                      dense: true,
                                    ),
                                  ),
                                if (!open)
                                  Text(
                                    r.counted == null
                                        ? 'Not counted • stock unchanged'
                                        : 'Counted: ${r.counted} • Variance: ${r.variance ?? 'Unknown'} ${r.unit}',
                                  ),
                                if (!open &&
                                    r.variance != null &&
                                    r.cost != null)
                                  Text(
                                    inventoryMoney(
                                      inventoryValue(
                                        r.variance,
                                        r.cost,
                                      ),
                                    ),
                                  ),
                              ],
                            );
                            final input = SizedBox(
                              width:
                                  size.maxWidth > 500 ? 170 : double.infinity,
                              child: TextField(
                                controller: controllers[r.id],
                                focusNode: focus[r.id],
                                enabled: open && manager && !busy,
                                keyboardType:
                                    const TextInputType.numberWithOptions(
                                  decimal: true,
                                ),
                                textInputAction: index == rows.length - 1
                                    ? TextInputAction.done
                                    : TextInputAction.next,
                                decoration: InputDecoration(
                                  labelText: 'Count · ${r.unit}',
                                  hintText: 'Not counted',
                                ),
                                style:
                                    Theme.of(context).textTheme.headlineSmall,
                                onChanged: (_) => setState(() => dirty = true),
                                onSubmitted: (_) {
                                  if (index < rows.length - 1) {
                                    focus[rows[index + 1].id]!.requestFocus();
                                  }
                                },
                              ),
                            );
                            return size.maxWidth > 500
                                ? Row(
                                    crossAxisAlignment:
                                        CrossAxisAlignment.start,
                                    children: [
                                      Expanded(child: description),
                                      const SizedBox(width: 16),
                                      input,
                                    ],
                                  )
                                : Column(
                                    crossAxisAlignment:
                                        CrossAxisAlignment.start,
                                    children: [
                                      description,
                                      const SizedBox(height: 10),
                                      input,
                                    ],
                                  );
                          },
                        ),
                      );
                    },
                  ),
                ),
              ],
            );
          },
        ),
        bottomNavigationBar: open && manager
            ? SafeArea(
                top: false,
                child: Padding(
                  padding: const EdgeInsets.all(16),
                  child: Row(
                    children: [
                      Expanded(
                        child: OutlinedButton(
                          onPressed: busy ? null : () => _save(false),
                          child: const Text('Save progress'),
                        ),
                      ),
                      const SizedBox(width: 12),
                      Expanded(
                        child: FilledButton(
                          onPressed: busy ? null : () => _save(true),
                          child: Text(
                            busy ? 'Saving…' : 'Complete count',
                          ),
                        ),
                      ),
                    ],
                  ),
                ),
              )
            : null,
      ),
    );
  }

  void _resolve(InventoryCountLine row, {required bool keepMine}) {
    setState(() {
      final id = row.id;
      revisions[id] = row.revision;
      baselines[id] = row.counted ?? '';
      if (!keepMine) {
        controllers[id]!.text = baselines[id]!;
        bottleCounts.remove(id);
      }
      dirty = _hasUnsaved;
      error = null;
    });
  }

  /// Entries the server turned out to have already (see build) are no longer unsaved.
  void _alreadySaved(List<InventoryCountLine> rows) {
    if (!mounted || !open) return;
    final conflicts = rows.any((r) => r.revision > (revisions[r.id] ?? 0));
    setState(() {
      dirty = _hasUnsaved;
      if (!conflicts) error = null;
    });
    if (conflicts || dirty) return;
    ScaffoldMessenger.of(context).showSnackBar(
      const SnackBar(content: Text('Your entries are saved.')),
    );
  }

  bool get _hasUnsaved =>
      bottleCounts.isNotEmpty ||
      controllers.entries.any(
        (e) => !_sameCount(e.value.text.trim(), baselines[e.key]!),
      );

  Future<void> _save(bool complete) async {
    final rows =
        ref.read(inventoryCountLinesProvider(widget.count.id)).valueOrNull;
    if (rows == null) return;
    final values = <Map<String, dynamic>>[];
    for (final r in rows) {
      final text = controllers[r.id]!.text.trim();
      final problem = inventoryNumberValidation(text, optional: true);
      if (problem != null) {
        setState(() => error = '${r.name}: $problem');
        return;
      }
      // Only submit values this device changed. The RPC keeps saved values for
      // omitted rows, so a stale screen cannot erase another manager's count.
      final bottles = _bottles(r);
      if (!_sameCount(text, baselines[r.id]!) ||
          (bottles != null && bottles != r.bottles)) {
        values.add(_value(r));
      }
    }
    if (complete &&
        !await confirmInventory(
          context,
          'Complete this count?',
          'Counted quantities will replace stock for these locations and create permanent history.',
        )) {
      return;
    }
    await _send(
      values,
      complete: complete,
      saved: complete
          ? 'Count completed. Stock and history updated.'
          : 'Count progress saved.',
    );
  }

  Map<String, dynamic> _value(InventoryCountLine r) {
    final text = controllers[r.id]!.text.trim();
    final bottles = _bottles(r);
    return {
      'id': r.id,
      'edit_revision': revisions[r.id]!,
      'quantity': text.isEmpty ? null : text,
      if (bottles != null) 'bottles': bottles.toJson(),
    };
  }

  Future<void> _send(
    List<Map<String, dynamic>> values, {
    required bool complete,
    required String saved,
  }) async {
    setState(() {
      busy = true;
      error = null;
    });
    try {
      assertInventoryScope(ref, widget.scope, userId);
      await ref
          .read(inventoryRepositoryProvider)
          .saveCount(widget.count.id, values, complete: complete);
      if (!mounted) return;
      for (final value in values) {
        final id = value['id'] as String;
        baselines[id] = value['quantity'] as String? ?? '';
        revisions[id] = (value['edit_revision'] as int) + 1;
      }
      setState(() {
        // Saving one product leaves anything typed in the other rows unsaved.
        dirty = controllers.entries.any(
          (e) => !_sameCount(e.value.text.trim(), baselines[e.key]!),
        );
        if (complete) closed = 'completed';
      });
      ref.invalidate(inventoryCountLinesProvider(widget.count.id));
      refreshInventory(ref, widget.scope);
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(content: Text(saved)),
      );
    } catch (e) {
      if (mounted) {
        setState(() => error = inventoryError(e));
        _reloadIfRefused(e);
      }
    } finally {
      if (mounted) setState(() => busy = false);
    }
  }

  /// A save the server refused means this screen may be stale (for example the count was
  /// closed on another device), so its status and rows are reloaded.
  void _reloadIfRefused(Object error) {
    if (error is! PostgrestException) return;
    ref.invalidate(inventoryCountLinesProvider(widget.count.id));
    refreshInventory(ref, widget.scope);
  }

  Future<void> _cancel() async {
    if (!await confirmInventory(
      context,
      'Cancel this count?',
      'Saved entries will remain in count history. Stock will not change.',
    )) {
      return;
    }
    setState(() => busy = true);
    try {
      assertInventoryScope(ref, widget.scope, userId);
      await ref
          .read(inventoryRepositoryProvider)
          .saveCount(widget.count.id, const [], cancel: true);
      if (!mounted) return;
      setState(() {
        dirty = false;
        closed = 'cancelled';
      });
      refreshInventory(ref, widget.scope);
    } catch (e) {
      if (mounted) {
        setState(() => error = inventoryError(e));
        _reloadIfRefused(e);
      }
    } finally {
      if (mounted) setState(() => busy = false);
    }
  }
}
