import 'package:flutter/material.dart';
import 'package:supabase_flutter/supabase_flutter.dart';

import '../../../core/errors/edit_conflict.dart';
import '../../../core/errors/transport_failure.dart';
import '../../venues/domain/venue_clock.dart';
import '../../venues/presentation/venue_time_widgets.dart';
import '../domain/time_entry.dart';
import 'time_review_screen.dart' show correctionDaysBack;

/// "35 minutes", or "5.25 hours" from an hour up.
String formatBreakLength(Duration d) => d.inMinutes < 60
    ? '${d.inMinutes} minute${d.inMinutes == 1 ? '' : 's'}'
    : '${(d.inMinutes / 60).toStringAsFixed(2)} hours';

/// A manager's correction of someone's punch: when it ended, and its breaks. The usual reason to
/// change a break is that nobody tapped End break, so the rest of the shift counted as one.
class PunchCorrectionDialog extends StatefulWidget {
  const PunchCorrectionDialog({
    super.key,
    required this.entry,
    required this.clock,
    required this.name,
    required this.save,
  });

  final TimeEntry entry;
  final VenueClock clock;
  final String name;
  final Future<void> Function({
    DateTime? out,
    List<TimeBreak>? breaks,
    required String reason,
  }) save;

  @override
  State<PunchCorrectionDialog> createState() => _PunchCorrectionDialogState();
}

class _PunchCorrectionDialogState extends State<PunchCorrectionDialog> {
  final _reason = TextEditingController();
  late final List<TimeBreak> _breaks = [...widget.entry.breaks];
  DateTime? _out;
  bool _breaksChanged = false, _saving = false;
  String? _error;

  @override
  void dispose() {
    _reason.dispose();
    super.dispose();
  }

  /// Asks for a venue time and turns it into an instant. Null when cancelled or when the time
  /// was skipped by a clock change, which is explained in the dialog.
  Future<DateTime?> _pick(DateTime initial) async {
    final clock = widget.clock;
    final nowWall = clock.now;
    final picked = await pickVenueDateTime(
      context,
      initial: clock.wall(initial),
      nowWall: nowWall,
      // Any punch the review lists can be corrected; the correction RPC decides what is allowed.
      daysBack: correctionDaysBack(nowWall, clock.wall(widget.entry.clockInAt)),
    );
    if (picked == null || !mounted) return null;
    final instant = clock.instantOrNull(picked);
    setState(
      () => _error = instant == null
          ? "That time doesn't exist on this date because clocks go forward. Choose another time."
          : null,
    );
    return instant;
  }

  Future<void> _changeClockOut() async {
    final out = await _pick(_out ?? widget.entry.clockOutAt ?? DateTime.now());
    if (out == null || !mounted) return;
    setState(() {
      if (!out.isAfter(widget.entry.clockInAt)) {
        _error = 'The clock-out must be after the clock-in.';
      } else if (out.isAfter(DateTime.now())) {
        _error = "The clock-out can't be in the future.";
      } else {
        _out = out;
      }
    });
  }

  Future<void> _changeBreakEnd(int index) async {
    final b = _breaks[index];
    final end = await _pick(b.endAt ?? b.startAt);
    if (end == null || !mounted) return;
    setState(() {
      if (!end.isAfter(b.startAt)) {
        _error = 'The break must end after it started.';
      } else if (end.isAfter(DateTime.now())) {
        _error = "The break can't end in the future.";
      } else {
        _breaks[index] =
            TimeBreak(type: b.type, startAt: b.startAt, endAt: end);
        _breaksChanged = true;
        if (breaksOverlap(_breaks)) _error = _overlapError;
      }
    });
  }

  static const _overlapError =
      'Two breaks overlap. Change when one ends, or remove one.';

  Future<void> _save() async {
    if (_breaksChanged && breaksOverlap(_breaks)) {
      setState(() => _error = _overlapError);
      return;
    }
    setState(() {
      _saving = true;
      _error = null;
    });
    try {
      await widget.save(
        out: _out,
        breaks: _breaksChanged ? _breaks : null,
        reason: _reason.text.trim(),
      );
      if (mounted) Navigator.pop(context);
    } catch (error) {
      if (!mounted) return;
      setState(() {
        _saving = false;
        _error = switch (error) {
          PostgrestException(:final code) when isEditConflict(code) =>
            'This punch changed while you had it open. Close this and look at it again.',
          PostgrestException(code: '42501') =>
            "You can't correct this punch. Your own hours need another manager.",
          PostgrestException(code: '22023', :final message)
              when message.contains('overlap') =>
            _overlapError,
          PostgrestException(code: '22023') =>
            'Use a clock-out after the clock-in and before now.',
          _ when isTransportFailure(error) =>
            'Could not reach the server. Check your connection and try again.',
          _ => 'The correction could not be saved. Please try again.',
        };
      });
    }
  }

  @override
  Widget build(BuildContext context) {
    final format = widget.clock.formatDateTime;
    final out = _out ?? widget.entry.clockOutAt;
    final ready = (_out != null || _breaksChanged) &&
        _reason.text.trim().isNotEmpty &&
        !_saving;
    return PopScope(
      canPop: !_saving,
      child: AlertDialog(
        title: Text('Correct hours: ${widget.name}'),
        content: SizedBox(
          width: 440,
          child: SingleChildScrollView(
            child: Column(
              mainAxisSize: MainAxisSize.min,
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                Text('Clocked in ${format(widget.entry.clockInAt)}'),
                Row(
                  children: [
                    Expanded(
                      child: Text(
                        out == null
                            ? 'Still clocked in'
                            : 'Clocked out ${format(out)}',
                      ),
                    ),
                    TextButton(
                      onPressed: _saving ? null : _changeClockOut,
                      child: const Text('Change clock-out'),
                    ),
                  ],
                ),
                for (final (i, b) in _breaks.indexed) ...[
                  const Divider(),
                  Text(
                    '${b.type == 'paid' ? 'Paid' : 'Unpaid'} break '
                    '${format(b.startAt)} to '
                    '${b.endAt == null ? 'not ended' : format(b.endAt!)}'
                    '${b.endAt == null ? '' : ' (${formatBreakLength(b.duration)})'}',
                  ),
                  Wrap(
                    children: [
                      TextButton(
                        onPressed: _saving ? null : () => _changeBreakEnd(i),
                        child: const Text('Change break end'),
                      ),
                      TextButton(
                        onPressed: _saving
                            ? null
                            : () => setState(() {
                                  _breaks.removeAt(i);
                                  _breaksChanged = true;
                                  _error = null;
                                }),
                        child: const Text('Remove break'),
                      ),
                    ],
                  ),
                ],
                const SizedBox(height: 8),
                TextField(
                  controller: _reason,
                  enabled: !_saving,
                  maxLength: 500,
                  decoration:
                      const InputDecoration(labelText: 'Reason for correction'),
                  onChanged: (_) => setState(() {}),
                ),
                if (_error != null)
                  Text(
                    _error!,
                    style:
                        TextStyle(color: Theme.of(context).colorScheme.error),
                  ),
              ],
            ),
          ),
        ),
        actions: [
          TextButton(
            onPressed: _saving ? null : () => Navigator.pop(context),
            child: const Text('Cancel'),
          ),
          FilledButton(
            onPressed: ready ? _save : null,
            child: Text(_saving ? 'Saving…' : 'Save correction'),
          ),
        ],
      ),
    );
  }
}
