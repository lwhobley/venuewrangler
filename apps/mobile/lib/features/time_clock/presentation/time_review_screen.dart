import 'dart:convert';
import 'dart:typed_data';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import '../../../core/network/supabase_providers.dart';
import '../../../core/privacy/screen_security.dart';
import '../../venues/application/venue_clock.dart';
import '../../venues/application/venues_providers.dart';
import '../../venues/presentation/venue_time_widgets.dart';
import '../application/time_clock_providers.dart';
import '../data/time_review_repository.dart';
import '../domain/time_entry.dart';
import 'hours_csv_export.dart';
import 'punch_correction_dialog.dart';

final timeReviewRepositoryProvider =
    Provider((ref) => TimeReviewRepository(ref.watch(supabaseClientProvider)));
final timeReviewProvider = FutureProvider.autoDispose
    .family<TimeReview, ({String venueId, DateTime from, DateTime to})>(
        (ref, key) async {
  final repository = ref.watch(timeReviewRepositoryProvider);
  final (entries, people, retained) = await (
    repository.entries(key.venueId, key.from, key.to),
    repository.people(key.venueId, key.from, key.to),
    repository.retained(key.venueId, key.from, key.to),
  ).wait;
  return TimeReview(
    entries: [...entries, for (final r in retained) r.entry]
      ..sort((a, b) => a.clockInAt.compareTo(b.clockInAt)),
    names: {
      for (final p in people.entries) p.key: p.value ?? 'Team member',
      for (final r in retained) r.entry.userId: r.name ?? 'Deleted account',
    },
    deletedAccounts: {for (final r in retained) r.entry.id},
  );
});

class TimeReviewScreen extends ConsumerStatefulWidget {
  const TimeReviewScreen({super.key});
  @override
  ConsumerState<TimeReviewScreen> createState() => _TimeReviewScreenState();
}

class _TimeReviewScreenState extends ConsumerState<TimeReviewScreen> {
  DateTime? _month;
  bool _exporting = false;

  String _summary(TimeEntry e, VenueClock clock) {
    final unpaid = e.unpaidBreakDuration;
    return '${clock.formatDateTime(e.clockInAt)} to '
        '${e.clockOutAt == null ? 'Open' : clock.formatDateTime(e.clockOutAt!)}\n'
        '${(e.workedDuration.inMinutes / 60).toStringAsFixed(2)} hours'
        '${unpaid.inMinutes > 0 ? ', after ${formatBreakLength(unpaid)} unpaid break' : ''}'
        '${e.hasOverlappingBreaks ? '\nBreaks overlap. Check them.' : ''}';
  }

  Future<void> _export(
    ({String venueId, DateTime from, DateTime to}) key,
    DateTime month,
    VenueClock clock,
  ) async {
    final messenger = ScaffoldMessenger.of(context);
    setState(() => _exporting = true);
    try {
      // The list may have been open for a while: the file always has the hours as they are now.
      final review = await ref.refresh(timeReviewProvider(key).future);
      await exportHoursCsv(
        fileName: 'hours-${month.year}-${month.month}.csv',
        bytes: Uint8List.fromList(
          utf8.encode(
            hoursCsv(review.entries, review.names, clock.formatDateTime),
          ),
        ),
      );
    } catch (_) {
      messenger.showSnackBar(
        const SnackBar(
          content: Text('Could not export hours. Please try again.'),
        ),
      );
    } finally {
      if (mounted) setState(() => _exporting = false);
    }
  }

  Future<void> _correct(
    TimeEntry entry,
    ({String venueId, DateTime from, DateTime to}) key,
    VenueClock clock,
    String name,
  ) async {
    if (!ensureSupported(context, clock)) return;
    final container = ProviderScope.containerOf(context, listen: false);
    final repository = ref.read(timeReviewRepositoryProvider);
    var tried = false;
    await showDialog<void>(
      context: context,
      builder: (_) => PunchCorrectionDialog(
        entry: entry,
        clock: clock,
        name: name,
        save: ({out, breaks, required reason}) {
          tried = true;
          return repository.correct(
            entry,
            out: out,
            breaks: breaks,
            reason: reason,
          );
        },
      ),
    );
    if (!tried) return;
    // Also after a refusal: the punch may have changed since it was listed.
    container
      ..invalidate(timeReviewProvider(key))
      ..invalidate(venueClockBoardProvider(key.venueId));
  }

  @override
  Widget build(BuildContext context) {
    final venue = ref.watch(activeVenueProvider);
    final clock = ref.watch(venueClockProvider);
    if (venue == null ||
        ref.watch(canManageActiveVenueProvider).valueOrNull != true) {
      return const Scaffold(
        body: Center(child: Text('Manager access required.')),
      );
    }
    final month = _month ?? DateTime.utc(clock.now.year, clock.now.month);
    final key = (
      venueId: venue.id,
      from: clock.instant(month),
      to: clock.instant(DateTime.utc(month.year, month.month + 1))
    );
    final review = ref.watch(timeReviewProvider(key));
    return SecureScreen(
      child: Scaffold(
        appBar: AppBar(
          title: const Text('Hours and payroll'),
          actions: [
            IconButton(
              icon: const Icon(Icons.refresh),
              tooltip: 'Refresh hours',
              onPressed: () => ref.invalidate(timeReviewProvider(key)),
            ),
            IconButton(
              icon: _exporting
                  ? const SizedBox.square(
                      dimension: 20,
                      child: CircularProgressIndicator(strokeWidth: 2),
                    )
                  : const Icon(Icons.download),
              tooltip: 'Export CSV',
              onPressed: _exporting ? null : () => _export(key, month, clock),
            ),
          ],
        ),
        body: Column(
          children: [
            const UnsupportedTimezoneBanner(),
            Row(
              mainAxisAlignment: MainAxisAlignment.center,
              children: [
                IconButton(
                  icon: const Icon(Icons.chevron_left),
                  onPressed: () => setState(
                    () => _month = DateTime.utc(month.year, month.month - 1),
                  ),
                ),
                Text(
                  '${month.year}-${month.month.toString().padLeft(2, '0')} - ${venue.timezone}',
                ),
                IconButton(
                  icon: const Icon(Icons.chevron_right),
                  onPressed: () => setState(
                    () => _month = DateTime.utc(month.year, month.month + 1),
                  ),
                ),
              ],
            ),
            const Padding(
              padding: EdgeInsets.all(8),
              child: Text(
                'Open punches are provisional. Export includes unpaid-break deductions.',
              ),
            ),
            if (review.isLoading && review.hasValue)
              const LinearProgressIndicator(),
            Expanded(
              child: review.when(
                loading: () => const Center(child: CircularProgressIndicator()),
                error: (_, __) => Center(
                  child: TextButton(
                    onPressed: () => ref.invalidate(timeReviewProvider(key)),
                    child: const Text('Could not load hours. Retry'),
                  ),
                ),
                data: (data) => data.entries.isEmpty
                    ? const Center(child: Text('No punches in this month.'))
                    : ListView(
                        children: [
                          for (final e in data.entries)
                            ListTile(
                              title:
                                  Text(data.names[e.userId] ?? 'Team member'),
                              subtitle: Text(_summary(e, clock)),
                              isThreeLine: true,
                              trailing: data.deletedAccounts.contains(e.id)
                                  ? const Text('Account deleted')
                                  : TextButton(
                                      onPressed: () => _correct(
                                        e,
                                        key,
                                        clock,
                                        data.names[e.userId] ?? 'Team member',
                                      ),
                                      child: const Text('Correct'),
                                    ),
                            ),
                        ],
                      ),
              ),
            ),
          ],
        ),
      ),
    );
  }
}

/// How many days back from [nowWall] the correction date picker must reach so the punch's
/// own clock-in day ([clockInWall]) is selectable. At least 1 (yesterday), as before.
int correctionDaysBack(DateTime nowWall, DateTime clockInWall) {
  final today = DateTime.utc(nowWall.year, nowWall.month, nowWall.day);
  final clockInDay =
      DateTime.utc(clockInWall.year, clockInWall.month, clockInWall.day);
  final days = today.difference(clockInDay).inDays;
  return days < 1 ? 1 : days;
}
