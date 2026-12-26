import 'dart:async';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import '../../../core/theme/app_radii.dart';
import '../../../core/theme/ops_colors.dart';
import '../../../core/widgets/status_chip.dart';

import '../../../core/errors/app_error.dart';
import '../../venues/application/venue_location_providers.dart';
import '../../venues/application/venues_providers.dart';
import '../../venues/presentation/venue_location_dialog.dart';
import '../application/time_clock_providers.dart';
import '../domain/time_entry.dart';
import '../../venues/application/venue_clock.dart';
import '../../schedules/application/schedules_providers.dart';
import 'punch_correction_dialog.dart' show formatBreakLength;
import 'time_review_screen.dart';

class TimeClockScreen extends ConsumerStatefulWidget {
  const TimeClockScreen({super.key});

  @override
  ConsumerState<TimeClockScreen> createState() => _TimeClockScreenState();
}

class _TimeClockScreenState extends ConsumerState<TimeClockScreen> {
  int _selectedTab = 0; // 0: My Time Clock, 1: Clock Board
  bool _isProcessing = false;

  Future<void> _handleClockIn(String venueId) async {
    if (!ref.read(timeClockPunchSupportedProvider)) return;
    setState(() => _isProcessing = true);
    try {
      final repo = ref.read(timeClockRepositoryProvider);
      final fix = await ref.read(locationServiceProvider).currentFix();
      await repo.clockIn(
        venueId: venueId,
        lat: fix.lat,
        lng: fix.lng,
        accuracyM: fix.accuracyM,
        mocked: fix.mocked,
      );
      if (mounted) {
        ScaffoldMessenger.of(context).showSnackBar(
          const SnackBar(content: Text('Clocked in successfully.')),
        );
      }
    } on AppError catch (e) {
      if (mounted) {
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(
            content: Text(
              e.message,
              style: TextStyle(color: Theme.of(context).colorScheme.onError),
            ),
            backgroundColor: Theme.of(context).colorScheme.error,
          ),
        );
      }
    } finally {
      _punchEnded(venueId);
    }
  }

  Future<void> _handleClockOut(TimeEntry activeEntry, String venueId) async {
    if (!ref.read(timeClockPunchSupportedProvider)) return;
    final onBreak = activeEntry.activeBreak;
    if (onBreak != null && !await _confirmClockOutOnBreak(onBreak)) return;
    if (!mounted) return;
    setState(() => _isProcessing = true);
    try {
      final repo = ref.read(timeClockRepositoryProvider);
      final fix = await ref.read(locationServiceProvider).currentFix();
      await repo.clockOut(
        entryId: activeEntry.id,
        lat: fix.lat,
        lng: fix.lng,
        accuracyM: fix.accuracyM,
        mocked: fix.mocked,
      );
      if (mounted) {
        ScaffoldMessenger.of(context).showSnackBar(
          const SnackBar(content: Text('Clocked out successfully.')),
        );
      }
    } on AppError catch (e) {
      if (mounted) {
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(
            content: Text(
              e.message,
              style: TextStyle(color: Theme.of(context).colorScheme.onError),
            ),
            backgroundColor: Theme.of(context).colorScheme.error,
          ),
        );
      }
    } finally {
      _punchEnded(venueId);
    }
  }

  /// Clocking out ends an open break too, so a forgotten "End break" turns everything since into
  /// break time.
  Future<bool> _confirmClockOutOnBreak(TimeBreak onBreak) async {
    final length = formatBreakLength(onBreak.duration);
    return await showDialog<bool>(
          context: context,
          builder: (context) => AlertDialog(
            title: const Text("You're still on a break"),
            content: Text(
              onBreak.type == 'paid'
                  ? 'Your paid break has been running for $length. Clocking out ends it now.'
                  : 'Your unpaid break has been running for $length, and clocking out now takes '
                      'all of it off your hours. If you went back to work and forgot to tap End '
                      'break, clock out and ask your manager to correct it.',
            ),
            actions: [
              TextButton(
                onPressed: () => Navigator.pop(context, false),
                child: const Text('Not yet'),
              ),
              FilledButton(
                onPressed: () => Navigator.pop(context, true),
                child: const Text('Clock out'),
              ),
            ],
          ),
        ) ??
        false;
  }

  Future<void> _handleStartBreak(TimeEntry activeEntry, String venueId) async {
    if (!ref.read(timeClockPunchSupportedProvider)) return;
    final type = await showDialog<String>(
      context: context,
      builder: (context) => SimpleDialog(
        title: const Text('Start Break'),
        children: [
          SimpleDialogOption(
            onPressed: () => Navigator.of(context).pop('paid'),
            child: ListTile(
              leading: Icon(Icons.coffee, color: context.ops.info.fg),
              title: const Text('Paid Break (15 min)'),
            ),
          ),
          SimpleDialogOption(
            onPressed: () => Navigator.of(context).pop('unpaid'),
            child: ListTile(
              leading: Icon(Icons.restaurant, color: context.ops.warning.fg),
              title: const Text('Unpaid Meal Break (30+ min)'),
            ),
          ),
        ],
      ),
    );

    if (type == null || !mounted) return;

    setState(() => _isProcessing = true);
    try {
      final repo = ref.read(timeClockRepositoryProvider);
      await repo.startBreak(entry: activeEntry, type: type);
    } on AppError catch (e) {
      if (mounted) {
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(
            content: Text(
              e.message,
              style: TextStyle(color: Theme.of(context).colorScheme.onError),
            ),
            backgroundColor: Theme.of(context).colorScheme.error,
          ),
        );
      }
    } finally {
      _punchEnded(venueId);
    }
  }

  Future<void> _handleEndBreak(TimeEntry activeEntry, String venueId) async {
    if (!ref.read(timeClockPunchSupportedProvider)) return;
    setState(() => _isProcessing = true);
    try {
      final repo = ref.read(timeClockRepositoryProvider);
      await repo.endBreak(entry: activeEntry);
    } on AppError catch (e) {
      if (mounted) {
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(
            content: Text(
              e.message,
              style: TextStyle(color: Theme.of(context).colorScheme.onError),
            ),
            backgroundColor: Theme.of(context).colorScheme.error,
          ),
        );
      }
    } finally {
      _punchEnded(venueId);
    }
  }

  /// Reloads the clock state even when the punch failed: the server may have recorded it and
  /// only the reply was lost, or refused it because the state on screen was out of date.
  void _punchEnded(String venueId) {
    if (!mounted) return;
    setState(() => _isProcessing = false);
    _refresh(venueId);
  }

  void _refresh(String venueId) {
    ref.invalidate(activeTimeEntryProvider(venueId));
    ref.invalidate(openElsewhereTimeEntryProvider(venueId));
    ref.invalidate(myTimeEntriesProvider(venueId));
    ref.invalidate(venueClockBoardProvider(venueId));
  }

  String _formatDuration(Duration d) {
    final hours = d.inHours.toString().padLeft(2, '0');
    final minutes = (d.inMinutes % 60).toString().padLeft(2, '0');
    final seconds = (d.inSeconds % 60).toString().padLeft(2, '0');
    return '$hours:$minutes:$seconds';
  }

  @override
  Widget build(BuildContext context) {
    final venue = ref.watch(activeVenueProvider);
    if (venue == null) {
      return const Scaffold(
        body: Center(child: Text('No venue selected.')),
      );
    }

    final activeEntryAsync = ref.watch(activeTimeEntryProvider(venue.id));
    final openElsewhere =
        ref.watch(openElsewhereTimeEntryProvider(venue.id)).valueOrNull;
    final myEntriesAsync = ref.watch(myTimeEntriesProvider(venue.id));
    final boardAsync = ref.watch(venueClockBoardProvider(venue.id));
    final punchSupported = ref.watch(timeClockPunchSupportedProvider);

    return Scaffold(
      appBar: AppBar(
        title: const Text('Time Clock'),
        actions: [
          if (ref.watch(canManageActiveVenueProvider).valueOrNull == true)
            IconButton(
              icon: const Icon(Icons.receipt_long_outlined),
              tooltip: 'Review hours and export payroll',
              onPressed: () => Navigator.of(context).push(
                MaterialPageRoute<void>(
                  builder: (_) => const TimeReviewScreen(),
                ),
              ),
            ),
          IconButton(
            icon: const Icon(Icons.refresh),
            tooltip: 'Refresh',
            onPressed: () => _refresh(venue.id),
          ),
        ],
      ),
      body: RefreshIndicator(
        onRefresh: () async => _refresh(venue.id),
        child: SingleChildScrollView(
          physics: const AlwaysScrollableScrollPhysics(),
          padding: const EdgeInsets.all(16),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              if (ref.watch(activeVenueMissingGeofenceProvider).valueOrNull ==
                  true) ...[
                MissingGeofenceBanner(venueId: venue.id),
                const SizedBox(height: 16),
              ],
              // Segmented switch between My Punch and Clock Board
              SegmentedButton<int>(
                segments: const [
                  ButtonSegment(
                    value: 0,
                    icon: Icon(Icons.timer_outlined),
                    label: Text('My Time Clock'),
                  ),
                  ButtonSegment(
                    value: 1,
                    icon: Icon(Icons.people_outline),
                    label: Text('Clock Board'),
                  ),
                ],
                selected: {_selectedTab},
                onSelectionChanged: (val) =>
                    setState(() => _selectedTab = val.first),
              ),
              const SizedBox(height: 16),

              if (_selectedTab == 0) ...[
                // Active Punch Status Banner
                if (activeEntryAsync.hasError && activeEntryAsync.hasValue)
                  const _MayBeOutOfDate(),
                activeEntryAsync.when(
                  // A reload without a connection must not take the Clock Out button away.
                  skipError: true,
                  loading: () => const Center(
                    child: Padding(
                      padding: EdgeInsets.all(32),
                      child: CircularProgressIndicator(),
                    ),
                  ),
                  error: (_, __) => Card(
                    color: context.ops.danger.bg,
                    child: const Padding(
                      padding: EdgeInsets.all(16),
                      child: Text(
                        'Could not load clock status. Pull to refresh.',
                      ),
                    ),
                  ),
                  data: (activeEntry) {
                    final isClockedIn = activeEntry != null;
                    final isOnBreak = activeEntry?.isOnBreak ?? false;
                    final venueClock = ref.watch(venueClockProvider);

                    final statusColor = isOnBreak
                        ? context.ops.warning.fg
                        : isClockedIn
                            ? context.ops.success.fg
                            : context.ops.neutral.fg;

                    final statusText = isOnBreak
                        ? 'ON BREAK'
                        : isClockedIn
                            ? 'CLOCKED IN'
                            : 'CLOCKED OUT';

                    return Card(
                      elevation: 2,
                      shape: RoundedRectangleBorder(
                        borderRadius: BorderRadius.circular(AppRadii.card),
                        side: BorderSide(
                          color: statusColor.withAlpha(80),
                          width: 1.5,
                        ),
                      ),
                      child: Padding(
                        padding: const EdgeInsets.symmetric(
                          vertical: 24,
                          horizontal: 20,
                        ),
                        child: Column(
                          children: [
                            Container(
                              padding: const EdgeInsets.symmetric(
                                horizontal: 16,
                                vertical: 6,
                              ),
                              decoration: BoxDecoration(
                                color: statusColor.withAlpha(25),
                                borderRadius: BorderRadius.circular(20),
                              ),
                              child: Text(
                                statusText,
                                style: Theme.of(context)
                                    .textTheme
                                    .titleMedium
                                    ?.copyWith(
                                      color: statusColor,
                                      letterSpacing: 1.2,
                                    ),
                              ),
                            ),
                            const SizedBox(height: 16),
                            _EverySecond(
                              builder: (context) => Column(
                                mainAxisSize: MainAxisSize.min,
                                children: [
                                  Text(
                                    _formatClockFace(venueClock.now),
                                    style: Theme.of(context)
                                        .textTheme
                                        .displayLarge,
                                  ),
                                  if (isClockedIn) ...[
                                    const SizedBox(height: 4),
                                    Text(
                                      'Shift elapsed: ${_formatDuration(activeEntry.totalElapsed)}',
                                      style:
                                          Theme.of(context).textTheme.bodySmall,
                                    ),
                                    if (isOnBreak &&
                                        activeEntry.activeBreak != null) ...[
                                      const SizedBox(height: 2),
                                      Text(
                                        'Current ${activeEntry.activeBreak!.type} break: ${_formatDuration(activeEntry.activeBreak!.duration)}',
                                        style: Theme.of(context)
                                            .textTheme
                                            .labelLarge
                                            ?.copyWith(
                                              color: context.ops.warning.fg,
                                            ),
                                      ),
                                    ],
                                  ],
                                ],
                              ),
                            ),
                            const SizedBox(height: 24),
                            // Action Buttons
                            if (!punchSupported)
                              _MobileOnlyNotice(isClockedIn: isClockedIn)
                            else if (!isClockedIn) ...[
                              if (openElsewhere != null) ...[
                                Text(
                                  'You are clocked in at another venue. '
                                  'Clock out there before clocking in here.',
                                  textAlign: TextAlign.center,
                                  style: Theme.of(context)
                                      .textTheme
                                      .labelLarge
                                      ?.copyWith(color: context.ops.warning.fg),
                                ),
                                const SizedBox(height: 12),
                              ],
                              FilledButton.icon(
                                onPressed:
                                    _isProcessing || openElsewhere != null
                                        ? null
                                        : () => _handleClockIn(venue.id),
                                icon: const Icon(Icons.login),
                                label: const Text('Clock In'),
                                style: FilledButton.styleFrom(
                                  backgroundColor: context.ops.success.fg,
                                  foregroundColor:
                                      Theme.of(context).colorScheme.surface,
                                  minimumSize: const Size.fromHeight(50),
                                ),
                              ),
                            ] else ...[
                              Row(
                                children: [
                                  Expanded(
                                    child: OutlinedButton.icon(
                                      onPressed: _isProcessing
                                          ? null
                                          : () => isOnBreak
                                              ? _handleEndBreak(
                                                  activeEntry,
                                                  venue.id,
                                                )
                                              : _handleStartBreak(
                                                  activeEntry,
                                                  venue.id,
                                                ),
                                      icon: Icon(
                                        isOnBreak
                                            ? Icons.play_arrow
                                            : Icons.pause,
                                      ),
                                      label: Text(
                                        isOnBreak ? 'End Break' : 'Take Break',
                                      ),
                                      style: OutlinedButton.styleFrom(
                                        minimumSize: const Size.fromHeight(48),
                                      ),
                                    ),
                                  ),
                                  const SizedBox(width: 12),
                                  Expanded(
                                    child: FilledButton.icon(
                                      onPressed: _isProcessing
                                          ? null
                                          : () => _handleClockOut(
                                                activeEntry,
                                                venue.id,
                                              ),
                                      icon: const Icon(Icons.logout),
                                      label: const Text('Clock Out'),
                                      style: FilledButton.styleFrom(
                                        backgroundColor:
                                            Theme.of(context).colorScheme.error,
                                        foregroundColor: Theme.of(context)
                                            .colorScheme
                                            .onError,
                                        minimumSize: const Size.fromHeight(48),
                                      ),
                                    ),
                                  ),
                                ],
                              ),
                            ],
                          ],
                        ),
                      ),
                    );
                  },
                ),
                const SizedBox(height: 24),

                // Recent Punches Section
                Text(
                  'Recent Punches',
                  style: Theme.of(context).textTheme.titleLarge,
                ),
                const SizedBox(height: 8),
                myEntriesAsync.when(
                  loading: () => const Center(
                    child: Padding(
                      padding: EdgeInsets.all(16),
                      child: CircularProgressIndicator(),
                    ),
                  ),
                  error: (_, __) => const Text(
                    'Could not load punch history. Pull to refresh.',
                  ),
                  data: (entries) {
                    if (entries.isEmpty) {
                      return const Card(
                        child: Padding(
                          padding: EdgeInsets.all(24),
                          child: Center(
                            child: Text('No punch history recorded yet.'),
                          ),
                        ),
                      );
                    }

                    return ListView.separated(
                      shrinkWrap: true,
                      physics: const NeverScrollableScrollPhysics(),
                      itemCount: entries.length,
                      separatorBuilder: (_, __) => const SizedBox(height: 8),
                      itemBuilder: (context, index) {
                        final entry = entries[index];
                        final inTime =
                            ref.read(venueClockProvider).wall(entry.clockInAt);
                        final outTime = entry.clockOutAt == null
                            ? null
                            : ref
                                .read(venueClockProvider)
                                .wall(entry.clockOutAt!);
                        Widget title(BuildContext context) => Text(
                              '${inTime.month}/${inTime.day} — ${_formatDuration(entry.workedDuration)}',
                              style: Theme.of(context).textTheme.titleMedium,
                            );

                        return Card(
                          elevation: 1,
                          child: ListTile(
                            leading: CircleAvatar(
                              backgroundColor: entry.isOpen
                                  ? context.ops.success.bg
                                  : context.ops.neutral.bg,
                              child: Icon(
                                entry.isOpen ? Icons.timer : Icons.done,
                                color: entry.isOpen
                                    ? context.ops.success.fg
                                    : context.ops.neutral.fg,
                              ),
                            ),
                            // Only a punch with no clock-out has a duration that grows.
                            title: entry.clockOutAt == null
                                ? _EverySecond(builder: title)
                                : title(context),
                            subtitle: Text(
                              'In: ${_formatTime(inTime)} • Out: ${outTime != null ? _formatTime(outTime) : 'Active'}',
                            ),
                            trailing: entry.locationAnomaly != null
                                ? const StatusChip(
                                    label: 'Flagged Fix',
                                    tone: Tone.warning,
                                    dense: true,
                                  )
                                : null,
                          ),
                        );
                      },
                    );
                  },
                ),
              ] else ...[
                // Clock Board (Active Staff on Duty)
                if (ref.watch(canManageActiveVenueProvider).valueOrNull != true)
                  const Padding(
                    padding: EdgeInsets.all(12),
                    child: Text(
                      'Only managers can view the full clock board. Your own punches appear under My Time Clock.',
                    ),
                  ),
                Text(
                  'Active Staff on Duty',
                  style: Theme.of(context).textTheme.titleLarge,
                ),
                const SizedBox(height: 8),
                if (boardAsync.hasError && boardAsync.hasValue)
                  const _MayBeOutOfDate(),
                boardAsync.when(
                  skipError: true,
                  loading: () => const Center(
                    child: Padding(
                      padding: EdgeInsets.all(16),
                      child: CircularProgressIndicator(),
                    ),
                  ),
                  error: (_, __) => const Text(
                    'Could not load clock board. Pull to refresh.',
                  ),
                  data: (entries) {
                    final openEntries = entries.where((e) => e.isOpen).toList();
                    if (openEntries.isEmpty) {
                      return const Card(
                        child: Padding(
                          padding: EdgeInsets.all(24),
                          child: Center(
                            child: Text('No staff currently clocked in.'),
                          ),
                        ),
                      );
                    }

                    return ListView.separated(
                      shrinkWrap: true,
                      physics: const NeverScrollableScrollPhysics(),
                      itemCount: openEntries.length,
                      separatorBuilder: (_, __) => const SizedBox(height: 8),
                      itemBuilder: (context, index) {
                        final entry = openEntries[index];
                        return Card(
                          elevation: 1,
                          child: ListTile(
                            leading: CircleAvatar(
                              backgroundColor: entry.isOnBreak
                                  ? context.ops.warning.bg
                                  : context.ops.success.bg,
                              child: Icon(
                                entry.isOnBreak ? Icons.coffee : Icons.person,
                                color: entry.isOnBreak
                                    ? context.ops.warning.fg
                                    : context.ops.success.fg,
                              ),
                            ),
                            title: Text(
                              ref
                                      .watch(
                                        scheduleRosterForVenueProvider(
                                          venue.id,
                                        ),
                                      )
                                      .valueOrNull
                                      ?.where((m) => m.userId == entry.userId)
                                      .firstOrNull
                                      ?.displayName ??
                                  'Team member',
                              style: Theme.of(context).textTheme.titleMedium,
                            ),
                            subtitle: Text(
                              entry.isOnBreak
                                  ? 'On Break (${entry.activeBreak?.type})'
                                  : 'Clocked in at ${_formatTime(ref.read(venueClockProvider).wall(entry.clockInAt))}',
                            ),
                            trailing: Text(
                              _formatDuration(entry.workedDuration),
                              style: Theme.of(context).textTheme.labelLarge,
                            ),
                          ),
                        );
                      },
                    );
                  },
                ),
              ],
            ],
          ),
        ),
      ),
    );
  }

  String _formatTime(DateTime dt) {
    final hour = dt.hour.toString().padLeft(2, '0');
    final minute = dt.minute.toString().padLeft(2, '0');
    return '$hour:$minute';
  }

  // Same local-time convention as _formatTime, with seconds for the live clock face.
  String _formatClockFace(DateTime dt) {
    final hour = dt.hour.toString().padLeft(2, '0');
    final minute = dt.minute.toString().padLeft(2, '0');
    final second = dt.second.toString().padLeft(2, '0');
    return '$hour:$minute:$second';
  }
}

/// Rebuilds [builder] once a second on its own timer, so the live clock and running durations
/// tick without rebuilding the rest of the screen.
class _EverySecond extends StatefulWidget {
  const _EverySecond({required this.builder});

  final WidgetBuilder builder;

  @override
  State<_EverySecond> createState() => _EverySecondState();
}

class _EverySecondState extends State<_EverySecond> {
  late final Timer _ticker;

  @override
  void initState() {
    super.initState();
    _ticker = Timer.periodic(const Duration(seconds: 1), (_) {
      if (mounted) setState(() {});
    });
  }

  @override
  void dispose() {
    _ticker.cancel();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) => widget.builder(context);
}

/// Shown in place of the punch buttons on web, where a GPS fix can't be trusted.
class _MayBeOutOfDate extends StatelessWidget {
  const _MayBeOutOfDate();

  @override
  Widget build(BuildContext context) => Padding(
        padding: const EdgeInsets.only(bottom: 8),
        child: Text(
          'Could not refresh. This may be out of date.',
          textAlign: TextAlign.center,
          style: Theme.of(context)
              .textTheme
              .bodySmall
              ?.copyWith(color: context.ops.warning.fg),
        ),
      );
}

class _MobileOnlyNotice extends StatelessWidget {
  const _MobileOnlyNotice({required this.isClockedIn});

  final bool isClockedIn;

  @override
  Widget build(BuildContext context) {
    return Container(
      padding: const EdgeInsets.all(12),
      decoration: BoxDecoration(
        color: context.ops.info.bg,
        borderRadius: BorderRadius.circular(AppRadii.tile),
      ),
      child: Row(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Icon(Icons.smartphone, color: context.ops.info.fg),
          const SizedBox(width: 12),
          Expanded(
            child: Text.rich(
              TextSpan(
                children: [
                  TextSpan(
                    text: 'Clock in/out requires the mobile app',
                    style: Theme.of(context).textTheme.titleMedium,
                  ),
                  TextSpan(
                    text: isClockedIn
                        ? '. Use the Venue Wrangler app on your phone to take '
                            'breaks or clock out; your punches below stay up to date.'
                        : '. Use the Venue Wrangler app on your phone to clock in; '
                            'your punch history is still available here.',
                  ),
                ],
              ),
            ),
          ),
        ],
      ),
    );
  }
}

/// Shown to managers when the venue has no clock-in location: every punch is refused with
/// `venue_geofence_required` until one is set, so say so and offer the fix in place.
class MissingGeofenceBanner extends StatelessWidget {
  const MissingGeofenceBanner({super.key, required this.venueId});

  final String venueId;

  @override
  Widget build(BuildContext context) {
    final tone = context.ops.warning;
    return Card(
      color: tone.bg,
      child: Padding(
        padding: const EdgeInsets.all(16),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Row(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Icon(Icons.location_off_outlined, color: tone.fg),
                const SizedBox(width: 12),
                const Expanded(
                  child: Text(
                    "This venue's location isn't set up yet, so nobody can clock "
                    'in here. Set the venue location and clock-in radius to turn '
                    'the time clock on.',
                  ),
                ),
              ],
            ),
            Align(
              alignment: Alignment.centerRight,
              child: TextButton.icon(
                icon: const Icon(Icons.edit_location_alt_outlined),
                label: const Text('Set location'),
                onPressed: () => showDialog<bool>(
                  context: context,
                  builder: (_) => VenueLocationDialog(venueId: venueId),
                ),
              ),
            ),
          ],
        ),
      ),
    );
  }
}
