import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:image_picker/image_picker.dart';

import '../domain/bottle_count.dart';
import '../domain/inventory_v2.dart';
import 'bottle_level_control.dart';
import 'bottle_photo_screen.dart';
import 'inventory_widgets.dart';

/// Counts one product at one location as sealed bottles plus the level of each open one.
/// Returns null when the person leaves without using the count.
Future<BottleCount?> countBottles(
  BuildContext context, {
  required String venueId,
  required InventorySnapshot? snapshot,
  required InventoryCountLine line,
  required BottleCount initial,
  OpenBottle? add,
}) =>
    Navigator.push<BottleCount>(
      context,
      MaterialPageRoute(
        fullscreenDialog: true,
        builder: (_) => BottleCountScreen(
          venueId: venueId,
          snapshot: snapshot,
          line: line,
          initial: initial,
          add: add,
        ),
      ),
    );

class BottleCountScreen extends StatefulWidget {
  const BottleCountScreen({
    super.key,
    required this.venueId,
    required this.snapshot,
    required this.line,
    required this.initial,
    this.add,
  });

  final String venueId;
  final InventorySnapshot? snapshot;
  final InventoryCountLine line;
  final BottleCount initial;

  /// A bottle photographed before the product was chosen, added on top of [initial].
  final OpenBottle? add;

  @override
  State<BottleCountScreen> createState() => _BottleCountState();
}

class _BottleCountState extends State<BottleCountScreen> {
  late final sealed = TextEditingController(text: '${widget.initial.sealed}');
  late final open = [
    ...widget.initial.open,
    if (widget.add != null) widget.add!,
  ];
  bool done = false;

  int? get _sealed =>
      sealed.text.trim().isEmpty ? 0 : int.tryParse(sealed.text.trim());
  BottleCount get _count => BottleCount(sealed: _sealed ?? 0, open: open);

  @override
  void dispose() {
    sealed.dispose();
    super.dispose();
  }

  void _step(int by) => setState(
        () => sealed.text = '${((_sealed ?? 0) + by).clamp(0, 9999)}',
      );

  Future<void> _photograph(ImageSource source) async {
    final result = await photographBottle(
      context,
      venueId: widget.venueId,
      snapshot: widget.snapshot,
      lines: [widget.line],
      line: widget.line,
      source: source,
    );
    if (result != null && mounted) setState(() => open.add(result.bottle));
  }

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final changed = _count != widget.initial;
    return PopScope(
      canPop: done || !changed,
      onPopInvokedWithResult: (didPop, _) async {
        if (didPop) return;
        if (await confirmInventory(
              context,
              'Discard these bottles?',
              'This product keeps the count it had before.',
            ) &&
            mounted) {
          setState(() => done = true);
          if (context.mounted) Navigator.pop(context);
        }
      },
      child: Scaffold(
        appBar: AppBar(title: const Text('Count bottles')),
        body: ListView(
          padding: const EdgeInsets.all(16),
          children: [
            Text(widget.line.name, style: theme.textTheme.titleLarge),
            Text(
              [
                widget.line.location,
                if (widget.line.size != null) widget.line.size!,
              ].join(' • '),
            ),
            const SizedBox(height: 24),
            Text('Sealed bottles', style: theme.textTheme.titleMedium),
            const SizedBox(height: 8),
            Row(
              children: [
                IconButton.outlined(
                  tooltip: 'One fewer sealed bottle',
                  onPressed: (_sealed ?? 0) == 0 ? null : () => _step(-1),
                  icon: const Icon(Icons.remove),
                ),
                const SizedBox(width: 12),
                SizedBox(
                  width: 96,
                  child: TextField(
                    controller: sealed,
                    keyboardType: TextInputType.number,
                    inputFormatters: [
                      FilteringTextInputFormatter.digitsOnly,
                      LengthLimitingTextInputFormatter(4),
                    ],
                    textAlign: TextAlign.center,
                    style: theme.textTheme.headlineSmall,
                    decoration: const InputDecoration(labelText: 'Sealed'),
                    onChanged: (_) => setState(() {}),
                  ),
                ),
                const SizedBox(width: 12),
                IconButton.outlined(
                  tooltip: 'One more sealed bottle',
                  onPressed: () => _step(1),
                  icon: const Icon(Icons.add),
                ),
              ],
            ),
            const SizedBox(height: 24),
            Text('Open bottles', style: theme.textTheme.titleMedium),
            if (open.isEmpty)
              const Padding(
                padding: EdgeInsets.symmetric(vertical: 8),
                child: Text('None added yet.'),
              ),
            for (final (i, bottle) in open.indexed)
              Padding(
                padding: const EdgeInsets.only(top: 12),
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Row(
                      children: [
                        Expanded(
                          child: Text(
                            'Open bottle ${i + 1} • '
                            '${bottle.fromPhoto ? 'photo' : 'by hand'}',
                          ),
                        ),
                        IconButton(
                          tooltip: 'Remove open bottle ${i + 1}',
                          onPressed: () => setState(() => open.removeAt(i)),
                          icon: const Icon(Icons.delete_outline),
                        ),
                      ],
                    ),
                    BottleLevelControl(
                      percent: bottle.percent,
                      onChanged: (value) =>
                          setState(() => open[i] = bottle.withPercent(value)),
                    ),
                  ],
                ),
              ),
            const SizedBox(height: 16),
            Wrap(
              spacing: 8,
              runSpacing: 8,
              children: [
                FilledButton.tonalIcon(
                  onPressed: () => _photograph(ImageSource.camera),
                  icon: const Icon(Icons.photo_camera_outlined),
                  label: const Text('Take photo'),
                ),
                OutlinedButton(
                  onPressed: () => _photograph(ImageSource.gallery),
                  child: const Text('Choose photo'),
                ),
                TextButton(
                  onPressed: () => setState(
                    () => open.add(const OpenBottle(percent: 50)),
                  ),
                  child: const Text('Add by hand'),
                ),
              ],
            ),
          ],
        ),
        bottomNavigationBar: SafeArea(
          top: false,
          child: Padding(
            padding: const EdgeInsets.all(16),
            child: Row(
              children: [
                Expanded(
                  child: Text(
                    'Total: ${_count.quantity}',
                    style: theme.textTheme.titleLarge,
                  ),
                ),
                FilledButton(
                  onPressed: () {
                    setState(() => done = true);
                    Navigator.pop(context, _count);
                  },
                  child: const Text('Use this count'),
                ),
              ],
            ),
          ),
        ),
      ),
    );
  }
}
