import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:supabase_flutter/supabase_flutter.dart';

import '../../../core/errors/app_error.dart';
import '../../../core/widgets/dialog_save_button.dart';
import '../../venues/application/venue_clock.dart';
import '../../venues/presentation/venue_time_widgets.dart';
import '../application/crm_providers.dart';
import '../domain/crm_beo.dart';
import 'crm_beo_detail_screen.dart' show parseChargeCents;

/// Opens the edit form for [beo]. The BEO list reloads after a save.
Future<void> showEditBeoDialog(BuildContext context, CrmBeo beo) async {
  final container = ProviderScope.containerOf(context, listen: false);
  final clock = container.read(venueClockProvider);
  if (!ensureSupported(context, clock)) return;
  await showDialog<bool>(
    context: context,
    builder: (_) => _EditBeoDialog(
      beo: beo,
      clock: clock,
      save: (edited) async {
        try {
          await container
              .read(crmRepositoryProvider)
              .updateBeo(original: beo, edited: edited);
        } on PostgrestException catch (error) {
          if (error.code == '23505' &&
              error.message.contains('reservation_hold_conflict')) {
            throw const UnknownError(
              'This time overlaps an existing reservation or confirmed event. Choose another time.',
            );
          }
          rethrow;
        }
        container.invalidate(crmBeosProvider(beo.venueId));
      },
    ),
  );
}

/// A StatefulWidget of its own so the text controllers live exactly as long as the dialog.
class _EditBeoDialog extends StatefulWidget {
  const _EditBeoDialog({
    required this.beo,
    required this.clock,
    required this.save,
  });

  final CrmBeo beo;
  final VenueClock clock;
  final Future<void> Function(CrmBeo edited) save;

  @override
  State<_EditBeoDialog> createState() => _EditBeoDialogState();
}

class _EditBeoDialogState extends State<_EditBeoDialog> {
  late final _name = TextEditingController(text: widget.beo.eventName);
  late final _guests =
      TextEditingController(text: widget.beo.guestCount?.toString());
  late final _type = TextEditingController(text: widget.beo.eventType);
  late final _space = TextEditingController(text: widget.beo.venueSpace);
  late final _setup = TextEditingController(text: widget.beo.setupStyle);
  late final _appetizers =
      TextEditingController(text: widget.beo.menuAppetizers);
  late final _entrees = TextEditingController(text: widget.beo.menuEntrees);
  late final _desserts = TextEditingController(text: widget.beo.menuDesserts);
  late final _bar = TextEditingController(text: widget.beo.menuBarPackage);
  late final _requirements =
      TextEditingController(text: widget.beo.specialRequirements);
  late final _notes = TextEditingController(text: widget.beo.internalNotes);
  late final _minimum = TextEditingController(
    text: widget.beo.fbMinimumCents == null
        ? null
        : (widget.beo.fbMinimumCents! / 100).toStringAsFixed(2),
  );

  /// The stored instant until another time is picked, so an unchanged date is saved unchanged.
  late DateTime? _date = widget.beo.eventDate;

  /// The last pick was a time the venue's clock skips.
  bool _pickedGap = false;

  @override
  void dispose() {
    for (final controller in [
      _name,
      _guests,
      _type,
      _space,
      _setup,
      _appetizers,
      _entrees,
      _desserts,
      _bar,
      _requirements,
      _notes,
      _minimum,
    ]) {
      controller.dispose();
    }
    super.dispose();
  }

  Future<void> _pickDate() async {
    final now = widget.clock.now;
    final date = _date;
    final picked = await pickVenueDateTime(
      context,
      initial: date != null
          ? widget.clock.wall(date)
          : DateTime.utc(now.year, now.month, now.day + 30, 18),
      nowWall: now,
      daysForward: 730,
    );
    if (picked == null || !mounted) return;
    final instant = widget.clock.instantOrNull(picked);
    setState(() {
      _pickedGap = instant == null;
      if (instant != null) _date = instant;
    });
  }

  String? _validate() {
    if (_name.text.trim().isEmpty) return 'Event name is required';
    final guests = _guests.text.trim();
    if (guests.isNotEmpty && (int.tryParse(guests) ?? 0) <= 0) {
      return 'Enter a positive guest count';
    }
    final minimum = _minimum.text.trim();
    if (minimum.isNotEmpty && _minimumCents == null) {
      return 'Enter the minimum as an amount, up to 2 decimals';
    }
    if (_pickedGap) {
      return "That time doesn't exist on this date because clocks go forward. Choose another time.";
    }
    return null;
  }

  int? get _minimumCents {
    final text = _minimum.text.trim();
    return double.tryParse(text) == 0 ? 0 : parseChargeCents(text);
  }

  static String? _text(TextEditingController controller) {
    final text = controller.text.trim();
    return text.isEmpty ? null : text;
  }

  Future<void> _save() => widget.save(
        CrmBeo(
          id: widget.beo.id,
          venueId: widget.beo.venueId,
          leadId: widget.beo.leadId,
          eventName: _name.text.trim(),
          eventDate: _date,
          eventType: _text(_type),
          guestCount: int.tryParse(_guests.text.trim()),
          venueSpace: _text(_space),
          setupStyle: _text(_setup),
          fbMinimumCents: _minimumCents,
          menuAppetizers: _text(_appetizers),
          menuEntrees: _text(_entrees),
          menuDesserts: _text(_desserts),
          menuBarPackage: _text(_bar),
          specialRequirements: _text(_requirements),
          internalNotes: _text(_notes),
          assignedRepId: widget.beo.assignedRepId,
          status: widget.beo.status,
          createdAt: widget.beo.createdAt,
          updatedAt: widget.beo.updatedAt,
        ),
      );

  @override
  Widget build(BuildContext context) {
    final date = _date;
    Widget field(
      TextEditingController controller,
      String label, {
      int maxLines = 1,
    }) =>
        TextField(
          controller: controller,
          minLines: 1,
          maxLines: maxLines,
          decoration: InputDecoration(labelText: label),
        );

    return AlertDialog(
      title: const Text('Edit BEO'),
      content: SizedBox(
        width: 420,
        child: SingleChildScrollView(
          child: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              field(_name, 'Event name'),
              ListTile(
                contentPadding: EdgeInsets.zero,
                title: const Text('Event date and start time'),
                subtitle: Text(
                  date == null ? 'Not set' : widget.clock.formatDateTime(date),
                ),
                trailing: const Icon(Icons.calendar_today_outlined),
                onTap: _pickDate,
              ),
              TextField(
                controller: _guests,
                keyboardType: TextInputType.number,
                decoration: const InputDecoration(labelText: 'Guest count'),
              ),
              field(_type, 'Event type'),
              field(_space, 'Space'),
              field(_setup, 'Setup style'),
              field(_appetizers, 'Appetizers', maxLines: 3),
              field(_entrees, 'Entrées', maxLines: 3),
              field(_desserts, 'Desserts', maxLines: 3),
              field(_bar, 'Bar package', maxLines: 3),
              field(_requirements, 'Special requirements', maxLines: 3),
              field(_notes, 'Internal notes', maxLines: 3),
              TextField(
                controller: _minimum,
                keyboardType:
                    const TextInputType.numberWithOptions(decimal: true),
                decoration: const InputDecoration(
                  labelText: 'Food & beverage minimum',
                  prefixText: r'$',
                ),
              ),
            ],
          ),
        ),
      ),
      actions: [
        TextButton(
          onPressed: () => Navigator.of(context).maybePop(false),
          child: const Text('Cancel'),
        ),
        DialogSaveButton(label: 'Save', validate: _validate, save: _save),
      ],
    );
  }
}
