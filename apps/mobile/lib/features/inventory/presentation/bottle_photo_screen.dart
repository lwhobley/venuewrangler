import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:image_picker/image_picker.dart';

import '../../../core/errors/app_error.dart';
import '../../../core/theme/ops_colors.dart';
import '../../ai/application/ai_providers.dart';
import '../../ai/domain/ai_models.dart';
import '../application/bottle_photo.dart';
import '../domain/bottle_count.dart';
import '../domain/inventory_v2.dart';
import 'bottle_level_control.dart';

typedef PhotographedBottle = ({InventoryCountLine line, OpenBottle bottle});

/// Photographs one open bottle, shows what the reading saw, and returns the level the person
/// confirmed. Nothing is added without that confirmation, and an unclear photo suggests nothing.
///
/// With [line] the product is already chosen and the photo only double-checks it. Without it the
/// photo picks the product from [lines], and the person can change that too.
Future<PhotographedBottle?> photographBottle(
  BuildContext context, {
  required String venueId,
  required InventorySnapshot? snapshot,
  required List<InventoryCountLine> lines,
  InventoryCountLine? line,
  ImageSource source = ImageSource.camera,
}) =>
    Navigator.push<PhotographedBottle>(
      context,
      MaterialPageRoute(
        fullscreenDialog: true,
        builder: (_) => BottlePhotoScreen(
          venueId: venueId,
          snapshot: snapshot,
          lines: lines,
          line: line,
          source: source,
        ),
      ),
    );

class BottlePhotoScreen extends ConsumerStatefulWidget {
  const BottlePhotoScreen({
    super.key,
    required this.venueId,
    required this.snapshot,
    required this.lines,
    this.line,
    this.source = ImageSource.camera,
  });

  final String venueId;
  final InventorySnapshot? snapshot;
  final List<InventoryCountLine> lines;
  final InventoryCountLine? line;
  final ImageSource source;

  @override
  ConsumerState<BottlePhotoScreen> createState() => _BottlePhotoState();
}

class _BottlePhotoState extends ConsumerState<BottlePhotoScreen> {
  BottlePhoto? photo;
  BottlePhotoReading? reading;
  late InventoryCountLine? line = widget.line;
  bool picking = false, analysing = false;
  String? error;
  int? percent;

  /// Drops the answer for a photo that has since been retaken.
  int attempt = 0;

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addPostFrameCallback((_) => _take(widget.source));
  }

  Future<void> _take(ImageSource source) async {
    if (picking || !mounted) return;
    setState(() => picking = true);
    BottlePhoto? taken;
    String? problem;
    try {
      taken = await ref.read(bottlePhotoPickerProvider)(source);
    } on FormatException catch (e) {
      problem = e.message;
    } catch (_) {
      problem = source == ImageSource.camera
          ? 'The camera could not be opened. Check that Venue Wrangler may use '
              'it, or choose a photo instead.'
          : 'That photo could not be opened. Choose another one.';
    }
    if (!mounted) return;
    if (taken == null) {
      // Cancelling the first photo means there is nothing to show here.
      if (problem == null && photo == null) {
        Navigator.pop(context);
        return;
      }
      setState(() {
        picking = false;
        error = problem ?? error;
      });
      return;
    }
    final current = ++attempt;
    setState(() {
      picking = false;
      analysing = true;
      photo = taken;
      reading = null;
      percent = null;
      error = null;
      line = widget.line;
    });
    try {
      final result = await ref
          .read(aiRepositoryProvider)
          .readBottlePhoto(venueId: widget.venueId, photo: taken.bytes);
      if (!mounted || current != attempt) return;
      final matches = result.itemId == null
          ? const <InventoryCountLine>[]
          : widget.lines.where((l) => l.itemId == result.itemId).toList();
      setState(() {
        analysing = false;
        reading = result;
        percent = result.levelPercent;
        // The same product in two places is a real choice, so it is left to the person.
        line ??= matches.length == 1 ? matches.single : null;
      });
    } catch (e) {
      if (!mounted || current != attempt) return;
      setState(() {
        analysing = false;
        error = e is AppError
            ? '${e.message} You can still set the level by hand.'
            : 'The photo could not be read. You can still set the level by hand.';
      });
    }
  }

  String? get _issue => switch (reading?.issue) {
        BottlePhotoIssue.noBottle =>
          'No bottle was found. Retake it with one whole bottle in the middle, '
              'or set the level by hand.',
        BottlePhotoIssue.liquidNotVisible =>
          'The liquid line is not visible in this photo, so no level is '
              'suggested. Set it by hand.',
        BottlePhotoIssue.cutOff =>
          'Part of the bottle is out of view. Retake it with the whole bottle '
              'showing, or set the level by hand.',
        BottlePhotoIssue.unclear =>
          'The level was not clear enough to suggest. Retake the photo, or set '
              'it by hand.',
        null => null,
      };

  /// What the label says, when that needs the person's attention.
  String? get _productNote {
    final result = reading;
    if (result == null) return null;
    final seen = result.itemId == null
        ? null
        : widget.snapshot?.item(result.itemId!)?.name;
    if (widget.line != null) {
      return seen != null && result.itemId != widget.line!.itemId
          ? 'The label looks like $seen. Check that this is the right product '
              'and size.'
          : null;
    }
    if (line != null) return null;
    if (seen == null) {
      return result.labelText == null
          ? 'The product was not recognized. Choose it from this count.'
          : 'The label reads “${result.labelText}”. Choose the product from '
              'this count.';
    }
    return widget.lines.any((l) => l.itemId == result.itemId)
        ? 'This looks like $seen. Choose which location you are counting.'
        : 'This looks like $seen, which is not in this count. Choose another '
            'product, or go back.';
  }

  Future<void> _chooseLine() async {
    final seen = reading?.itemId == null
        ? null
        : widget.snapshot?.item(reading!.itemId!)?.name;
    final chosen = await showDialog<InventoryCountLine>(
      context: context,
      builder: (_) => _LinePicker(
        lines: widget.lines,
        initialSearch: widget.lines.any((l) => l.name == seen) && line == null
            ? seen
            : null,
      ),
    );
    if (chosen != null && mounted) setState(() => line = chosen);
  }

  void _add() => Navigator.pop<PhotographedBottle>(
        context,
        (
          line: line!,
          bottle: OpenBottle(
            percent: percent!,
            fromPhoto: reading != null,
            suggested: reading?.levelPercent,
          ),
        ),
      );

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final note = _productNote;
    final warn = _issue ?? error;
    return Scaffold(
      appBar: AppBar(title: const Text('Bottle photo')),
      body: photo == null
          ? Center(
              child: Padding(
                padding: const EdgeInsets.all(24),
                child: error == null
                    ? const CircularProgressIndicator()
                    : Column(
                        mainAxisSize: MainAxisSize.min,
                        children: [
                          Text(error!, textAlign: TextAlign.center),
                          const SizedBox(height: 16),
                          _sources(),
                        ],
                      ),
              ),
            )
          : ListView(
              padding: const EdgeInsets.all(16),
              children: [
                _MarkedPhoto(photo: photo!, reading: reading),
                const SizedBox(height: 16),
                if (analysing)
                  const Row(
                    children: [
                      SizedBox.square(
                        dimension: 20,
                        child: CircularProgressIndicator(strokeWidth: 2),
                      ),
                      SizedBox(width: 12),
                      Expanded(child: Text('Reading the bottle…')),
                    ],
                  )
                else ...[
                  if (warn != null) _Notice(warn),
                  if (widget.line != null)
                    Text(widget.line!.name, style: theme.textTheme.titleLarge)
                  else
                    ListTile(
                      contentPadding: EdgeInsets.zero,
                      title: Text(line?.name ?? 'Choose the product'),
                      subtitle: line == null
                          ? null
                          : Text('${line!.location} • check product and size'),
                      trailing: OutlinedButton(
                        onPressed: _chooseLine,
                        child: Text(line == null ? 'Choose' : 'Change'),
                      ),
                    ),
                  if (note != null) _Notice(note),
                  BottleLevelControl(
                    percent: percent,
                    onChanged: (value) => setState(() => percent = value),
                  ),
                  if (reading?.levelPercent != null)
                    Text(
                      percent == reading!.levelPercent
                          ? 'Suggested from the photo. Compare the line with the '
                              'bottle and correct it if needed.'
                          : 'The photo suggested ${reading!.levelPercent}%.',
                      style: theme.textTheme.bodySmall,
                    ),
                  const SizedBox(height: 16),
                  _sources(),
                ],
              ],
            ),
      bottomNavigationBar: photo == null
          ? null
          : SafeArea(
              top: false,
              child: Padding(
                padding: const EdgeInsets.all(16),
                child: FilledButton(
                  onPressed:
                      analysing || picking || percent == null || line == null
                          ? null
                          : _add,
                  child: const Text('Add this bottle'),
                ),
              ),
            ),
    );
  }

  Widget _sources() => Wrap(
        spacing: 8,
        runSpacing: 8,
        children: [
          OutlinedButton.icon(
            onPressed: picking ? null : () => _take(ImageSource.camera),
            icon: const Icon(Icons.photo_camera_outlined),
            label: Text(photo == null ? 'Take photo' : 'Retake photo'),
          ),
          TextButton(
            onPressed: picking ? null : () => _take(ImageSource.gallery),
            child: const Text('Choose photo'),
          ),
        ],
      );
}

class _Notice extends StatelessWidget {
  const _Notice(this.message);
  final String message;
  @override
  Widget build(BuildContext context) {
    final colors = context.ops.of(Tone.warning);
    return Container(
      margin: const EdgeInsets.only(bottom: 12),
      padding: const EdgeInsets.all(12),
      decoration: BoxDecoration(
        color: colors.bg,
        borderRadius: BorderRadius.circular(12),
      ),
      child: Row(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Icon(Icons.info_outline, color: colors.fg, size: 20),
          const SizedBox(width: 8),
          Expanded(child: Text(message, style: TextStyle(color: colors.fg))),
        ],
      ),
    );
  }
}

/// The photo with a line where the liquid was seen, so a wrong reading is easy to spot.
class _MarkedPhoto extends StatelessWidget {
  const _MarkedPhoto({required this.photo, required this.reading});
  final BottlePhoto photo;
  final BottlePhotoReading? reading;

  @override
  Widget build(BuildContext context) {
    final line = reading?.liquidLine;
    final scheme = Theme.of(context).colorScheme;
    final maxHeight = MediaQuery.sizeOf(context).height * 0.42;
    return Center(
      child: ConstrainedBox(
        constraints: BoxConstraints(maxHeight: maxHeight),
        child: AspectRatio(
          aspectRatio: photo.aspectRatio,
          child: ClipRRect(
            borderRadius: BorderRadius.circular(12),
            child: LayoutBuilder(
              builder: (context, box) => Stack(
                fit: StackFit.expand,
                children: [
                  Image.memory(
                    photo.bytes,
                    fit: BoxFit.fill,
                    semanticLabel: 'Bottle photo',
                  ),
                  if (line != null)
                    Positioned(
                      key: const Key('liquid-line'),
                      left: 0,
                      right: 0,
                      top: (line * box.maxHeight - 2)
                          .clamp(0.0, box.maxHeight - 4),
                      child: Container(
                        height: 4,
                        decoration: BoxDecoration(
                          color: scheme.primary,
                          border: Border.symmetric(
                            horizontal: BorderSide(color: scheme.onPrimary),
                          ),
                        ),
                      ),
                    ),
                ],
              ),
            ),
          ),
        ),
      ),
    );
  }
}

class _LinePicker extends StatefulWidget {
  const _LinePicker({required this.lines, this.initialSearch});
  final List<InventoryCountLine> lines;
  final String? initialSearch;
  @override
  State<_LinePicker> createState() => _LinePickerState();
}

class _LinePickerState extends State<_LinePicker> {
  late final search = TextEditingController(text: widget.initialSearch);

  @override
  void dispose() {
    search.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final query = search.text.trim().toLowerCase();
    final shown = widget.lines
        .where((l) => '${l.name} ${l.location}'.toLowerCase().contains(query))
        .toList();
    return AlertDialog(
      title: const Text('Choose the product'),
      content: SizedBox(
        width: 420,
        height: 420,
        child: Column(
          children: [
            TextField(
              controller: search,
              decoration: const InputDecoration(
                labelText: 'Search this count',
                prefixIcon: Icon(Icons.search),
              ),
              onChanged: (_) => setState(() {}),
            ),
            const SizedBox(height: 8),
            Expanded(
              child: shown.isEmpty
                  ? const Center(child: Text('No matching product'))
                  : ListView.builder(
                      itemCount: shown.length,
                      itemBuilder: (context, i) => ListTile(
                        title: Text(shown[i].name),
                        subtitle: Text(
                          [
                            shown[i].location,
                            if (shown[i].size != null) shown[i].size!,
                          ].join(' • '),
                        ),
                        onTap: () => Navigator.pop(context, shown[i]),
                      ),
                    ),
            ),
          ],
        ),
      ),
      actions: [
        TextButton(
          onPressed: () => Navigator.pop(context),
          child: const Text('Cancel'),
        ),
      ],
    );
  }
}
