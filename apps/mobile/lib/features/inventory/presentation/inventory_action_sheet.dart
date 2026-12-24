import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:uuid/uuid.dart';

import '../../../core/auth/auth_providers.dart';
import '../application/inventory_providers.dart';
import '../domain/inventory_v2.dart';
import 'inventory_widgets.dart';

Future<void> showInventoryAction(
  BuildContext context,
  InventoryScope scope,
  InventorySnapshot snapshot,
  InventoryStock stock,
  String action, {
  DateTime Function() now = DateTime.now,
}) =>
    showDialog<void>(
      context: context,
      builder: (_) => _ActionSheet(
        scope: scope,
        snapshot: snapshot,
        stock: stock,
        action: action,
        now: now,
      ),
    );

class _ActionSheet extends ConsumerStatefulWidget {
  const _ActionSheet({
    required this.scope,
    required this.snapshot,
    required this.stock,
    required this.action,
    required this.now,
  });
  final InventoryScope scope;
  final InventorySnapshot snapshot;
  final InventoryStock stock;
  final String action;
  final DateTime Function() now;
  @override
  ConsumerState<_ActionSheet> createState() => _ActionState();
}

class _ActionState extends ConsumerState<_ActionSheet> {
  static final Map<String, ({String id, DateTime at})> _pendingOperationIds =
      {};

  /// How long an ID whose outcome is unknown is reused by a reopened sheet.
  static const _retryWindow = Duration(minutes: 10);

  /// IDs this sheet has already sent; they never expire while it stays open.
  final _sentOperationIds = <String, String>{};
  final form = GlobalKey<FormState>();
  final quantity = TextEditingController(),
      reason = TextEditingController(),
      notes = TextEditingController();
  late final String? userId;
  String? destination, error, wasteReason;
  bool busy = false;

  @override
  void initState() {
    super.initState();
    userId = ref.read(currentUserIdProvider);
  }

  @override
  void dispose() {
    quantity.dispose();
    reason.dispose();
    notes.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final item = widget.snapshot.item(widget.stock.itemId)!;
    final destinations = widget.snapshot.activePositions
        .where(
          (p) =>
              p.itemId == item.id &&
              p.id != widget.stock.id &&
              p.quantity != null,
        )
        .toList();
    return PopScope(
      canPop: !busy,
      child: AlertDialog(
        title: Text(
          switch (widget.action) {
            'RECEIVE' => 'Receive stock',
            'TRANSFER' => 'Transfer stock',
            'WASTE' => 'Record waste',
            'COUNT' => 'Count location',
            _ => 'Adjust stock',
          },
        ),
        content: SizedBox(
          width: 480,
          child: SingleChildScrollView(
            child: Form(
              key: form,
              child: Column(
                mainAxisSize: MainAxisSize.min,
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Text(
                    item.name,
                    style: Theme.of(context).textTheme.titleLarge,
                  ),
                  Text(
                    '${item.sizeLabel}\n${widget.snapshot.location(widget.stock)}',
                  ),
                  const SizedBox(height: 12),
                  Text(
                    'Current: ${widget.stock.quantity ?? 'Unknown'} ${item.displayUnit}',
                  ),
                  const SizedBox(height: 16),
                  inventoryNumberField(
                    quantity,
                    widget.action == 'ADJUSTMENT' || widget.action == 'COUNT'
                        ? 'New quantity'
                        : 'Quantity',
                    positive: !{'COUNT', 'ADJUSTMENT'}.contains(widget.action),
                  ),
                  if (widget.action == 'TRANSFER') ...[
                    const SizedBox(height: 12),
                    DropdownButtonFormField<String>(
                      initialValue: destination,
                      isExpanded: true,
                      decoration:
                          const InputDecoration(labelText: 'To location'),
                      items: [
                        for (final p in destinations)
                          DropdownMenuItem(
                            value: p.id,
                            child: Text(widget.snapshot.location(p)),
                          ),
                      ],
                      validator: (v) =>
                          v == null ? 'Choose a destination' : null,
                      onChanged:
                          busy ? null : (v) => setState(() => destination = v),
                    ),
                    if (destinations.isEmpty)
                      const Text(
                        'Add another location for this item before transferring.',
                      ),
                  ],
                  if (widget.action == 'WASTE') ...[
                    const SizedBox(height: 12),
                    DropdownButtonFormField<String>(
                      initialValue: wasteReason,
                      decoration: const InputDecoration(
                        labelText: 'Waste reason',
                      ),
                      items: [
                        for (final r in inventoryWasteReasons)
                          DropdownMenuItem(value: r, child: Text(r)),
                      ],
                      validator: (v) => v == null ? 'Choose a reason' : null,
                      onChanged: (v) => setState(() => wasteReason = v),
                    ),
                  ],
                  if (widget.action == 'ADJUSTMENT' ||
                      wasteReason == 'Other') ...[
                    const SizedBox(height: 12),
                    TextFormField(
                      controller: reason,
                      decoration: const InputDecoration(labelText: 'Reason'),
                      validator: (v) => v == null || v.trim().isEmpty
                          ? 'A reason is required'
                          : null,
                    ),
                  ],
                  const SizedBox(height: 12),
                  TextField(
                    controller: notes,
                    decoration: const InputDecoration(
                      labelText: 'Notes (optional)',
                    ),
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
        ),
        actions: [
          TextButton(
            onPressed: busy ? null : () => Navigator.pop(context),
            child: const Text('Cancel'),
          ),
          FilledButton(
            onPressed: busy ? null : _save,
            child: Text(
              busy ? 'Saving…' : 'Confirm ${widget.action.toLowerCase()}',
            ),
          ),
        ],
      ),
    );
  }

  Future<void> _save() async {
    if (!form.currentState!.validate()) return;
    final operationKey = [
      userId,
      widget.scope.venueId,
      widget.stock.id,
      widget.action,
      quantity.text.trim(),
      destination,
      reason.text.trim(),
      wasteReason,
      notes.text.trim(),
    ].join('\u0000');
    // Do not size-evict pending keys: every entry here is still in-flight for retry
    // idempotency (completed keys are removed on success below). Dropping the oldest
    // would mint a new UUID on retry and bypass server-side p_operation_id dedupe.
    // They do expire: an ID whose response was lost may already be applied, and reusing it
    // for a later identical action would make the server skip that action as a duplicate.
    final now = widget.now();
    _pendingOperationIds
        .removeWhere((_, pending) => now.difference(pending.at) > _retryWindow);
    final operationId = _sentOperationIds[operationKey] ??=
        _pendingOperationIds[operationKey]?.id ?? const Uuid().v4();
    _pendingOperationIds[operationKey] = (id: operationId, at: now);
    setState(() {
      busy = true;
      error = null;
    });
    try {
      assertInventoryScope(ref, widget.scope, userId);
      await ref.read(inventoryRepositoryProvider).applyAction(
            widget.stock.id,
            widget.action,
            quantity.text.trim(),
            operationId: operationId,
            destinationId: destination,
            reason: widget.action == 'WASTE'
                ? (wasteReason == 'Other' ? reason.text.trim() : wasteReason)
                : reason.text.trim(),
            notes: notes.text.trim(),
          );
      _pendingOperationIds.remove(operationKey);
      if (!mounted) return;
      refreshInventory(ref, widget.scope);
      ref.invalidate(inventoryItemHistoryProvider(widget.stock.itemId));
      Navigator.pop(context);
    } catch (e) {
      if (mounted) setState(() => error = inventoryError(e));
    } finally {
      if (mounted) setState(() => busy = false);
    }
  }
}
