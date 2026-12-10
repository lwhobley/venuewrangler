import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../../core/errors/app_error.dart';
import '../../../core/theme/ops_colors.dart';
import '../../../core/widgets/show_dialog_disposing.dart';
import '../../venues/application/venue_clock.dart';
import '../../venues/application/venues_providers.dart';
import '../../workforce/application/workforce_providers.dart';
import '../../workforce/domain/workforce_models.dart';
import '../application/availability_providers.dart';
import '../domain/staff_availability.dart';

/// Days (`YYYY-MM-DD`) whose save is still in flight. Taps on them are ignored so two quick
/// edits of the same day can't race each other.
final _savingDaysProvider = StateProvider.autoDispose<Set<String>>((ref) => {});

const _weekdays = ['Mon', 'Tue', 'Wed', 'Thu', 'Fri', 'Sat', 'Sun'];
const _months = [
  'Jan',
  'Feb',
  'Mar',
  'Apr',
  'May',
  'Jun',
  'Jul',
  'Aug',
  'Sep',
  'Oct',
  'Nov',
  'Dec',
];

String _shortDate(DateTime date) =>
    '${_weekdays[date.weekday - 1]}, ${_months[date.month - 1]} ${date.day}';

String _rangeLabel(DateTime start) {
  final end = DateTime(start.year, start.month, start.day + 13);
  final startLabel = '${_months[start.month - 1]} ${start.day}';
  final endLabel = start.month == end.month
      ? '${end.day}'
      : '${_months[end.month - 1]} ${end.day}';
  return '$startLabel – $endLabel';
}

/// Two-week date-based availability screen.
///
/// Every venue member can set their own 14-day availability (Available, Preferred,
/// Unavailable, optional hours, and notes). Supervisors and managers also get a
/// Team tab showing all submitted availability for the same two-week window.
class AvailabilityScreen extends ConsumerStatefulWidget {
  const AvailabilityScreen({super.key});

  @override
  ConsumerState<AvailabilityScreen> createState() => _AvailabilityScreenState();
}

class _AvailabilityScreenState extends ConsumerState<AvailabilityScreen> {
  int _periodOffset = 0;

  DateTime _periodStart(DateTime todayWall) {
    final base = availabilityPeriodStart(todayWall);
    return DateTime(base.year, base.month, base.day + (_periodOffset * 14));
  }

  @override
  Widget build(BuildContext context) {
    final venue = ref.watch(activeVenueProvider);
    if (venue == null) {
      return const Scaffold(body: Center(child: Text('No venue selected.')));
    }

    final clock = ref.watch(venueClockProvider);
    final role = ref.watch(myVenueRoleProvider).valueOrNull;
    final canViewTeam = role != null && !usesEmployeeShell(role);
    final start = _periodStart(clock.now);
    final windowKey = (
      venueId: venue.id,
      startDateKey: formatIsoDate(start),
    );

    final periodBar = _PeriodHeader(
      label: _rangeLabel(start),
      isCurrent: _periodOffset == 0,
      onPrevious: () => setState(() => _periodOffset -= 1),
      onToday: () => setState(() => _periodOffset = 0),
      onNext: () => setState(() => _periodOffset += 1),
    );

    if (!canViewTeam) {
      return Scaffold(
        appBar: AppBar(title: const Text('Availability')),
        body: Column(
          children: [
            periodBar,
            const Divider(height: 1),
            Expanded(
              child: _MyAvailabilityTab(
                venueId: venue.id,
                start: start,
                todayWall: clock.now,
                windowKey: windowKey,
              ),
            ),
          ],
        ),
      );
    }

    return DefaultTabController(
      length: 2,
      child: Scaffold(
        appBar: AppBar(
          title: const Text('Availability'),
          bottom: const TabBar(
            tabs: [
              Tab(text: 'My availability'),
              Tab(text: 'Team'),
            ],
          ),
        ),
        body: Column(
          children: [
            periodBar,
            const Divider(height: 1),
            Expanded(
              child: TabBarView(
                children: [
                  _MyAvailabilityTab(
                    venueId: venue.id,
                    start: start,
                    todayWall: clock.now,
                    windowKey: windowKey,
                  ),
                  _TeamAvailabilityTab(
                    venueId: venue.id,
                    start: start,
                    windowKey: windowKey,
                  ),
                ],
              ),
            ),
          ],
        ),
      ),
    );
  }
}

class _PeriodHeader extends StatelessWidget {
  const _PeriodHeader({
    required this.label,
    required this.isCurrent,
    required this.onPrevious,
    required this.onToday,
    required this.onNext,
  });

  final String label;
  final bool isCurrent;
  final VoidCallback onPrevious;
  final VoidCallback onToday;
  final VoidCallback onNext;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    return Padding(
      padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 6),
      child: Row(
        children: [
          IconButton(
            tooltip: 'Previous two weeks',
            onPressed: onPrevious,
            icon: const Icon(Icons.chevron_left),
          ),
          Expanded(
            child: Column(
              children: [
                Text(
                  label,
                  style: theme.textTheme.titleMedium,
                  textAlign: TextAlign.center,
                ),
                Text(
                  'Two-week window',
                  style: theme.textTheme.bodySmall,
                ),
              ],
            ),
          ),
          if (!isCurrent)
            TextButton(
              onPressed: onToday,
              child: const Text('Today'),
            ),
          IconButton(
            tooltip: 'Next two weeks',
            onPressed: onNext,
            icon: const Icon(Icons.chevron_right),
          ),
        ],
      ),
    );
  }
}

class _MyAvailabilityTab extends ConsumerWidget {
  const _MyAvailabilityTab({
    required this.venueId,
    required this.start,
    required this.todayWall,
    required this.windowKey,
  });

  final String venueId;
  final DateTime start;
  final DateTime todayWall;
  final AvailabilityWindowKey windowKey;

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final asyncEntries = ref.watch(myAvailabilityProvider(windowKey));
    final dates = twoWeekDates(start);
    final todayKey = formatIsoDate(todayWall);

    return asyncEntries.when(
      loading: () => const Center(child: CircularProgressIndicator()),
      error: (_, __) => Center(
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            const Text('Could not load your availability.'),
            const SizedBox(height: 12),
            OutlinedButton(
              onPressed: () =>
                  ref.invalidate(myAvailabilityProvider(windowKey)),
              child: const Text('Retry'),
            ),
          ],
        ),
      ),
      data: (entries) {
        final byDate = <String, StaffAvailability>{
          for (final entry in entries) entry.dateKey: entry,
        };
        final savingDays = ref.watch(_savingDaysProvider);
        return RefreshIndicator(
          onRefresh: () =>
              ref.refresh(myAvailabilityProvider(windowKey).future),
          child: ListView(
            physics: const AlwaysScrollableScrollPhysics(),
            padding: const EdgeInsets.fromLTRB(16, 12, 16, 32),
            children: [
              Text(
                'Tap any day to set whether you can work, preferred hours, or time you are unavailable.',
                style: Theme.of(context).textTheme.bodySmall,
              ),
              const SizedBox(height: 12),
              _WeekSection(
                title: 'Week 1',
                dates: dates.sublist(0, 7),
                todayKey: todayKey,
                byDate: byDate,
                savingDays: savingDays,
                onTapDay: (date, existing) => _editDay(
                  context,
                  ref,
                  date: date,
                  existing: existing,
                ),
              ),
              const SizedBox(height: 16),
              _WeekSection(
                title: 'Week 2',
                dates: dates.sublist(7, 14),
                todayKey: todayKey,
                byDate: byDate,
                savingDays: savingDays,
                onTapDay: (date, existing) => _editDay(
                  context,
                  ref,
                  date: date,
                  existing: existing,
                ),
              ),
            ],
          ),
        );
      },
    );
  }

  Future<void> _editDay(
    BuildContext context,
    WidgetRef ref, {
    required DateTime date,
    required StaffAvailability? existing,
  }) async {
    final container = ProviderScope.containerOf(context, listen: false);
    final dayKey = formatIsoDate(date);
    if (container.read(_savingDaysProvider).contains(dayKey)) return;
    final notesController = TextEditingController(text: existing?.notes ?? '');

    final result = await showDialogDisposing<_DayEditResult>(
      disposables: [notesController],
      context: context,
      builder: (_) => _EditAvailabilityDialog(
        date: date,
        existing: existing,
        notesController: notesController,
      ),
    );
    if (result == null) return;

    final saving = container.read(_savingDaysProvider.notifier);
    saving.state = {...saving.state, dayKey};
    try {
      final repo = container.read(availabilityRepositoryProvider);
      if (result.clear) {
        await repo.clearDay(venueId: venueId, date: date);
      } else {
        await repo.upsertDay(
          venueId: venueId,
          date: date,
          status: result.status!,
          startMinute: result.startMinute,
          endMinute: result.endMinute,
          notes: result.notes,
        );
      }
      container.invalidate(myAvailabilityProvider(windowKey));
      container.invalidate(venueAvailabilityProvider(windowKey));
    } on AppError catch (error) {
      if (!context.mounted) return;
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(content: Text(error.message)),
      );
    } catch (_) {
      if (!context.mounted) return;
      ScaffoldMessenger.of(context).showSnackBar(
        const SnackBar(
          content: Text('Could not save availability. Please try again.'),
        ),
      );
    } finally {
      try {
        saving.state = {...saving.state}..remove(dayKey);
      } catch (_) {
        // The screen (and its provider) is gone; nothing left to update.
      }
    }
  }
}

class _WeekSection extends StatelessWidget {
  const _WeekSection({
    required this.title,
    required this.dates,
    required this.todayKey,
    required this.byDate,
    required this.savingDays,
    required this.onTapDay,
  });

  final String title;
  final List<DateTime> dates;
  final String todayKey;
  final Map<String, StaffAvailability> byDate;
  final Set<String> savingDays;
  final void Function(DateTime date, StaffAvailability? existing) onTapDay;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Padding(
          padding: const EdgeInsets.only(bottom: 8),
          child: Text(title, style: theme.textTheme.titleSmall),
        ),
        for (final date in dates) ...[
          _DayCard(
            date: date,
            isToday: formatIsoDate(date) == todayKey,
            entry: byDate[formatIsoDate(date)],
            isSaving: savingDays.contains(formatIsoDate(date)),
            onTap: () => onTapDay(date, byDate[formatIsoDate(date)]),
          ),
          const SizedBox(height: 8),
        ],
      ],
    );
  }
}

class _DayCard extends StatelessWidget {
  const _DayCard({
    required this.date,
    required this.isToday,
    required this.entry,
    required this.isSaving,
    required this.onTap,
  });

  final DateTime date;
  final bool isToday;
  final StaffAvailability? entry;
  final bool isSaving;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final label = _shortDate(date);
    final subtitle = entry == null
        ? 'Not set'
        : entry!.notes.isEmpty
            ? entry!.windowLabel
            : '${entry!.windowLabel} · ${entry!.notes}';

    return Card(
      margin: EdgeInsets.zero,
      child: ListTile(
        onTap: isSaving ? null : onTap,
        title: Row(
          children: [
            Text(label, style: theme.textTheme.titleSmall),
            if (isToday) ...[
              const SizedBox(width: 8),
              Text(
                'Today',
                style: theme.textTheme.labelSmall?.copyWith(
                  color: theme.colorScheme.primary,
                ),
              ),
            ],
          ],
        ),
        subtitle: Text(
          subtitle,
          maxLines: 2,
          overflow: TextOverflow.ellipsis,
        ),
        trailing: isSaving
            ? const SizedBox(
                width: 20,
                height: 20,
                child: CircularProgressIndicator(
                  strokeWidth: 2,
                  semanticsLabel: 'Saving',
                ),
              )
            : _StatusBadge(status: entry?.status),
      ),
    );
  }
}

class _StatusBadge extends StatelessWidget {
  const _StatusBadge({required this.status});

  final AvailabilityStatus? status;

  @override
  Widget build(BuildContext context) {
    final ops = context.ops;
    final (label, bg, fg) = switch (status) {
      AvailabilityStatus.available => (
          'Available',
          ops.success.bg,
          ops.success.fg,
        ),
      AvailabilityStatus.preferred => (
          'Preferred',
          ops.info.bg,
          ops.info.fg,
        ),
      AvailabilityStatus.unavailable => (
          'Unavailable',
          ops.danger.bg,
          ops.danger.fg,
        ),
      null => (
          'Set',
          Theme.of(context).colorScheme.surfaceContainerHighest,
          Theme.of(context).colorScheme.onSurfaceVariant,
        ),
    };
    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 4),
      decoration: BoxDecoration(
        color: bg,
        borderRadius: BorderRadius.circular(12),
      ),
      child: Text(
        label,
        style: Theme.of(context).textTheme.labelMedium?.copyWith(color: fg),
      ),
    );
  }
}

class _DayEditResult {
  const _DayEditResult.save({
    required this.status,
    required this.startMinute,
    required this.endMinute,
    required this.notes,
  }) : clear = false;

  const _DayEditResult.clear()
      : clear = true,
        status = null,
        startMinute = null,
        endMinute = null,
        notes = '';

  final bool clear;
  final AvailabilityStatus? status;
  final int? startMinute;
  final int? endMinute;
  final String notes;
}

class _EditAvailabilityDialog extends StatefulWidget {
  const _EditAvailabilityDialog({
    required this.date,
    required this.existing,
    required this.notesController,
  });

  final DateTime date;
  final StaffAvailability? existing;
  final TextEditingController notesController;

  @override
  State<_EditAvailabilityDialog> createState() =>
      _EditAvailabilityDialogState();
}

class _EditAvailabilityDialogState extends State<_EditAvailabilityDialog> {
  late AvailabilityStatus _status;
  late bool _allDay;
  late int _startMinute;
  late int _endMinute;
  String? _error;

  @override
  void initState() {
    super.initState();
    final existing = widget.existing;
    _status = existing?.status ?? AvailabilityStatus.available;
    _allDay = existing == null || existing.isAllDay;
    _startMinute = existing?.startMinute ?? 9 * 60;
    // Kept as a time of day (0..1439, where 0 is midnight); [_storedEndMinute] works out
    // whether it falls on the next day.
    _endMinute = (existing?.endMinute ?? 17 * 60) % 1440;
  }

  /// The end as stored: on the same day when it is after the start, otherwise the next morning
  /// (minutes past the start day's midnight, up to 2880).
  int get _storedEndMinute =>
      _endMinute > _startMinute ? _endMinute : _endMinute + 1440;

  bool get _endsNextDay => _storedEndMinute > 1440;

  Future<void> _pickTime({required bool isStart}) async {
    final initialMinute = isStart ? _startMinute : _endMinute;
    final picked = await showTimePicker(
      context: context,
      initialTime: TimeOfDay(
        hour: (initialMinute ~/ 60).clamp(0, 23),
        minute: initialMinute % 60,
      ),
    );
    if (picked == null || !mounted) return;
    final minutes = picked.hour * 60 + picked.minute;
    setState(() {
      if (isStart) {
        _startMinute = minutes;
      } else {
        _endMinute = minutes;
      }
      _error = null;
    });
  }

  void _save() {
    if (_status != AvailabilityStatus.unavailable &&
        !_allDay &&
        _endMinute == _startMinute) {
      setState(
        () => _error =
            'Start and end can’t be the same. Turn on All day instead.',
      );
      return;
    }
    Navigator.of(context).pop(
      _DayEditResult.save(
        status: _status,
        startMinute: _status == AvailabilityStatus.unavailable || _allDay
            ? null
            : _startMinute,
        endMinute: _status == AvailabilityStatus.unavailable || _allDay
            ? null
            : _storedEndMinute,
        notes: widget.notesController.text.trim(),
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    final showHours = _status != AvailabilityStatus.unavailable;
    return AlertDialog(
      title: Text(_shortDate(widget.date)),
      content: SingleChildScrollView(
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            SegmentedButton<AvailabilityStatus>(
              segments: const [
                ButtonSegment(
                  value: AvailabilityStatus.available,
                  label: Text('Available'),
                ),
                ButtonSegment(
                  value: AvailabilityStatus.preferred,
                  label: Text('Preferred'),
                ),
                ButtonSegment(
                  value: AvailabilityStatus.unavailable,
                  label: Text('Off'),
                ),
              ],
              selected: {_status},
              onSelectionChanged: (selection) => setState(() {
                _status = selection.first;
                _error = null;
              }),
            ),
            if (showHours) ...[
              const SizedBox(height: 12),
              SwitchListTile(
                contentPadding: EdgeInsets.zero,
                title: const Text('All day'),
                value: _allDay,
                onChanged: (value) => setState(() {
                  _allDay = value;
                  _error = null;
                }),
              ),
              if (!_allDay)
                Row(
                  children: [
                    Expanded(
                      child: OutlinedButton(
                        onPressed: () => _pickTime(isStart: true),
                        child: Text(formatMinuteOfDay(_startMinute)),
                      ),
                    ),
                    const Padding(
                      padding: EdgeInsets.symmetric(horizontal: 8),
                      child: Text('to'),
                    ),
                    Expanded(
                      child: OutlinedButton(
                        onPressed: () => _pickTime(isStart: false),
                        child: Text(formatMinuteOfDay(_endMinute)),
                      ),
                    ),
                  ],
                ),
              if (!_allDay && _endsNextDay && _endMinute != _startMinute)
                Padding(
                  padding: const EdgeInsets.only(top: 6),
                  child: Text(
                    'Ends the next morning',
                    textAlign: TextAlign.end,
                    style: Theme.of(context).textTheme.bodySmall,
                  ),
                ),
            ],
            const SizedBox(height: 12),
            TextField(
              controller: widget.notesController,
              maxLength: 300,
              maxLines: 2,
              decoration: const InputDecoration(
                labelText: 'Notes (optional)',
                hintText: 'e.g. Available after class at 3 PM',
                border: OutlineInputBorder(),
              ),
            ),
            if (_error != null) ...[
              const SizedBox(height: 8),
              Text(
                _error!,
                style: TextStyle(color: Theme.of(context).colorScheme.error),
              ),
            ],
          ],
        ),
      ),
      actions: [
        if (widget.existing != null)
          TextButton(
            onPressed: () =>
                Navigator.of(context).pop(const _DayEditResult.clear()),
            child: const Text('Clear'),
          ),
        TextButton(
          onPressed: () => Navigator.of(context).pop(),
          child: const Text('Cancel'),
        ),
        FilledButton(
          onPressed: _save,
          child: const Text('Save'),
        ),
      ],
    );
  }
}

class _TeamAvailabilityTab extends ConsumerWidget {
  const _TeamAvailabilityTab({
    required this.venueId,
    required this.start,
    required this.windowKey,
  });

  final String venueId;
  final DateTime start;
  final AvailabilityWindowKey windowKey;

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final asyncEntries = ref.watch(venueAvailabilityProvider(windowKey));
    final roster = ref.watch(rosterForVenueProvider(venueId)).valueOrNull ??
        const <RosterMember>[];
    final names = <String, String>{
      for (final member in roster)
        if (member.displayName != null && member.displayName!.trim().isNotEmpty)
          member.userId: member.displayName!.trim(),
    };

    return asyncEntries.when(
      loading: () => const Center(child: CircularProgressIndicator()),
      error: (_, __) => Center(
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            const Text('Could not load team availability.'),
            const SizedBox(height: 12),
            OutlinedButton(
              onPressed: () =>
                  ref.invalidate(venueAvailabilityProvider(windowKey)),
              child: const Text('Retry'),
            ),
          ],
        ),
      ),
      data: (entries) {
        if (entries.isEmpty) {
          return RefreshIndicator(
            onRefresh: () =>
                ref.refresh(venueAvailabilityProvider(windowKey).future),
            child: ListView(
              physics: const AlwaysScrollableScrollPhysics(),
              children: const [
                SizedBox(height: 64),
                Center(
                  child: Text(
                    'No team availability submitted for these two weeks.',
                  ),
                ),
              ],
            ),
          );
        }

        final grouped = <String, List<StaffAvailability>>{};
        for (final entry in entries) {
          grouped.putIfAbsent(entry.dateKey, () => []).add(entry);
        }
        final dates = twoWeekDates(start)
            .where((date) => grouped.containsKey(formatIsoDate(date)))
            .toList(growable: false);

        return RefreshIndicator(
          onRefresh: () =>
              ref.refresh(venueAvailabilityProvider(windowKey).future),
          child: ListView(
            physics: const AlwaysScrollableScrollPhysics(),
            padding: const EdgeInsets.fromLTRB(16, 12, 16, 32),
            children: [
              for (final date in dates) ...[
                Padding(
                  padding: const EdgeInsets.only(top: 8, bottom: 6),
                  child: Text(
                    _shortDate(date),
                    style: Theme.of(context).textTheme.titleSmall,
                  ),
                ),
                for (final entry in grouped[formatIsoDate(date)]!) ...[
                  Card(
                    margin: const EdgeInsets.only(bottom: 8),
                    child: ListTile(
                      title: Text(names[entry.userId] ?? 'Team member'),
                      subtitle: Text(
                        entry.notes.isEmpty
                            ? entry.windowLabel
                            : '${entry.windowLabel} · ${entry.notes}',
                        maxLines: 2,
                        overflow: TextOverflow.ellipsis,
                      ),
                      trailing: _StatusBadge(status: entry.status),
                    ),
                  ),
                ],
              ],
            ],
          ),
        );
      },
    );
  }
}
