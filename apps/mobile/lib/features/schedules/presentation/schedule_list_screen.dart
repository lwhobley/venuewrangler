import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:go_router/go_router.dart';
import 'package:supabase_flutter/supabase_flutter.dart';
import 'package:uuid/uuid.dart';

import '../../../core/auth/auth_providers.dart';
import '../../../core/errors/app_error.dart';
import '../../../core/errors/edit_conflict.dart';
import '../../../core/widgets/dialog_save_button.dart';
import '../../../core/widgets/show_dialog_disposing.dart';
import '../../../core/widgets/tab_shortcuts.dart';
import '../../ai/application/ai_providers.dart';
import '../../ai/domain/ai_models.dart';
import '../data/schedules_repository.dart' show SwapChanged;
import '../../availability/application/availability_check.dart';
import '../../availability/application/availability_providers.dart';
import '../../venues/application/venue_clock.dart';
import '../../venues/application/venues_providers.dart';
import '../../venues/presentation/venue_time_widgets.dart';
import '../../workforce/domain/workforce_models.dart';
import '../application/schedules_providers.dart';
import '../domain/shift.dart';

/// Whether the list also shows shifts that have ended. Off each time the screen opens.
final _showPastShiftsProvider = StateProvider.autoDispose<bool>((ref) => false);

/// Shift schedule for the active venue. Every venue member can view; only a manager tier can
/// create/delete (see schedules_schema.sql). The AI "Suggest coverage" action is advisory
/// only — every suggestion still goes through the same manual "Add shift" dialog a manager
/// would use anyway, satisfying features/ai/README.md's manual-fallback requirement.
class ScheduleListScreen extends ConsumerWidget {
  const ScheduleListScreen({super.key});

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final venue = ref.watch(activeVenueProvider);
    if (venue == null) {
      return const Scaffold(body: Center(child: Text('No venue selected.')));
    }

    final shiftsAsync = ref.watch(shiftsForVenueProvider(venue.id));
    final swapsAsync = ref.watch(shiftSwapsForVenueProvider(venue.id));
    final currentUserId = ref.watch(currentUserIdProvider);
    final canManage =
        ref.watch(canManageActiveVenueProvider).valueOrNull ?? false;
    final showPast = ref.watch(_showPastShiftsProvider);

    return Scaffold(
      appBar: AppBar(
        title: const Text('Schedule'),
        actions: [
          IconButton(
            icon: const Icon(Icons.view_timeline_outlined),
            tooltip: 'Schedule board',
            onPressed: () => context.go('/schedules/timeline'),
          ),
        ],
        bottom: tabShortcutsFor(ref, scheduleTabShortcuts),
      ),
      body: Column(
        children: [
          const UnsupportedTimezoneBanner(),
          Expanded(
            child: RefreshIndicator(
              onRefresh: () => Future.wait([
                ref.refresh(shiftsForVenueProvider(venue.id).future),
                ref.refresh(shiftSwapsForVenueProvider(venue.id).future),
              ]),
              child: shiftsAsync.when(
                loading: () => const Center(child: CircularProgressIndicator()),
                error: (_, __) => Center(
                  child: Column(
                    mainAxisSize: MainAxisSize.min,
                    children: [
                      const Text('Could not load the schedule.'),
                      const SizedBox(height: 12),
                      OutlinedButton(
                        onPressed: () =>
                            ref.invalidate(shiftsForVenueProvider(venue.id)),
                        child: const Text('Retry'),
                      ),
                    ],
                  ),
                ),
                data: (shifts) {
                  final pendingSwaps = swapsAsync.maybeWhen(
                    data: (swaps) =>
                        swaps.where((s) => s.status.isOpen).toList(),
                    orElse: () => const <ShiftSwap>[],
                  );
                  if (shifts.isEmpty && pendingSwaps.isEmpty) {
                    return LayoutBuilder(
                      builder: (context, constraints) => SingleChildScrollView(
                        physics: const AlwaysScrollableScrollPhysics(),
                        child: SizedBox(
                          height: constraints.maxHeight,
                          child: const Center(
                            child: Text('No shifts scheduled yet.'),
                          ),
                        ),
                      ),
                    );
                  }
                  final now = DateTime.now();
                  final upcoming = [
                    for (final shift in shifts)
                      if (!shift.hasEnded(now)) shift,
                  ];
                  // Most recent first; the repository returns oldest first.
                  final past = [
                    for (final shift in shifts.reversed)
                      if (shift.hasEnded(now)) shift,
                  ];
                  return ListView(
                    children: [
                      if (pendingSwaps.isNotEmpty) ...[
                        Padding(
                          padding: EdgeInsets.fromLTRB(16, 16, 16, 4),
                          child: Text(
                            'Swap requests',
                            style: Theme.of(context).textTheme.titleMedium,
                          ),
                        ),
                        for (final swap in pendingSwaps)
                          _SwapTile(
                            swap: swap,
                            currentUserId: currentUserId,
                            canManage: canManage,
                          ),
                        const Divider(),
                      ],
                      if (upcoming.isEmpty)
                        const ListTile(title: Text('No upcoming shifts.')),
                      for (final shift in upcoming)
                        _ShiftTile(
                          shift: shift,
                          currentUserId: currentUserId,
                          canManage: canManage,
                        ),
                      if (past.isNotEmpty) ...[
                        const Divider(),
                        TextButton.icon(
                          onPressed: () => ref
                              .read(_showPastShiftsProvider.notifier)
                              .state = !showPast,
                          icon: Icon(
                            showPast ? Icons.expand_less : Icons.history,
                          ),
                          label: Text(
                            showPast ? 'Hide past shifts' : 'Show past shifts',
                          ),
                        ),
                        if (showPast)
                          for (final shift in past)
                            _ShiftTile(
                              shift: shift,
                              currentUserId: currentUserId,
                              canManage: canManage,
                            ),
                      ],
                    ],
                  );
                },
              ),
            ),
          ),
        ],
      ),
      floatingActionButton: canManage
          ? Column(
              mainAxisAlignment: MainAxisAlignment.end,
              children: [
                FloatingActionButton.extended(
                  heroTag: 'suggest-coverage',
                  onPressed: () => _showSuggestDialog(context, ref, venue.id),
                  icon: const Icon(Icons.auto_awesome_outlined),
                  label: const Text('Suggest coverage'),
                ),
                const SizedBox(height: 12),
                FloatingActionButton.extended(
                  heroTag: 'add-shift',
                  onPressed: () => _showAddShiftDialog(context, ref, venue.id),
                  icon: const Icon(Icons.add),
                  label: const Text('Add shift'),
                ),
              ],
            )
          : null,
    );
  }

  Future<void> _showAddShiftDialog(
    BuildContext context,
    WidgetRef ref,
    String venueId, {
    String? prefillStaffId,
    String? prefillRoleLabel,
    DateTime? prefillStart,
    DateTime? prefillEnd,
  }) async {
    final container = ProviderScope.containerOf(context, listen: false);
    final clock = container.read(venueClockProvider);
    if (!ensureSupported(context, clock)) return;

    // Who can be assigned: the venue's roster (RPC venue_schedule_roster), not a typed user id.
    List<RosterMember> roster;
    try {
      roster =
          await container.read(scheduleRosterForVenueProvider(venueId).future);
    } catch (_) {
      if (!context.mounted) return;
      ScaffoldMessenger.of(context).showSnackBar(
        const SnackBar(content: Text("Couldn't load your team. Please retry.")),
      );
      return;
    }
    if (!context.mounted) return;
    final people = [...roster]..sort(
        (a, b) => (a.displayName ?? '').toLowerCase().compareTo(
              (b.displayName ?? '').toLowerCase(),
            ),
      );

    final roleLabelController = TextEditingController(text: prefillRoleLabel);
    final requestId = const Uuid().v4();
    final matches = people
        .where(
          (m) =>
              m.userId == prefillStaffId ||
              (prefillStaffId != null &&
                  m.displayName?.trim().toLowerCase() ==
                      prefillStaffId.trim().toLowerCase()),
        )
        .toList();
    String? staffId = matches.length == 1 ? matches.single.userId : null;
    // Venue wall times (see VenueClock): what the manager reads on the venue's clock.
    var start = prefillStart ?? clock.now;
    var end = prefillEnd ?? start.add(const Duration(hours: 4));

    await showDialogDisposing<bool>(
      context: context,
      disposables: [roleLabelController],
      builder: (context) => StatefulBuilder(
        builder: (context, setState) => AlertDialog(
          title: const Text('Add shift'),
          content: SingleChildScrollView(
            child: Column(
              mainAxisSize: MainAxisSize.min,
              children: [
                DropdownButtonFormField<String?>(
                  initialValue: staffId,
                  isExpanded: true,
                  decoration: const InputDecoration(labelText: 'Assigned to'),
                  items: [
                    const DropdownMenuItem<String?>(
                      value: null,
                      child: Text('Open shift (unassigned)'),
                    ),
                    for (final member in people)
                      DropdownMenuItem<String?>(
                        value: member.userId,
                        child: Text(member.displayName ?? 'Team member'),
                      ),
                  ],
                  onChanged: (value) => setState(() => staffId = value),
                ),
                const SizedBox(height: 12),
                TextField(
                  controller: roleLabelController,
                  decoration:
                      const InputDecoration(labelText: 'Role (e.g. bartender)'),
                ),
                const SizedBox(height: 12),
                ListTile(
                  contentPadding: EdgeInsets.zero,
                  title: const Text('Start'),
                  subtitle: Text(VenueClock.formatWallDateTime(start)),
                  trailing: const Icon(Icons.edit_calendar_outlined),
                  onTap: () async {
                    final picked = await pickVenueDateTime(
                      context,
                      initial: start,
                      nowWall: clock.now,
                    );
                    if (picked != null && context.mounted) {
                      setState(() => start = picked);
                    }
                  },
                ),
                ListTile(
                  contentPadding: EdgeInsets.zero,
                  title: const Text('End'),
                  subtitle: Text(VenueClock.formatWallDateTime(end)),
                  trailing: const Icon(Icons.edit_calendar_outlined),
                  onTap: () async {
                    final picked = await pickVenueDateTime(
                      context,
                      initial: end,
                      nowWall: clock.now,
                    );
                    if (picked != null && context.mounted) {
                      setState(() => end = picked);
                    }
                  },
                ),
              ],
            ),
          ),
          actions: [
            TextButton(
              onPressed: () => Navigator.of(context).pop(false),
              child: const Text('Cancel'),
            ),
            // The form stays open until the shift is saved, so a retry sends the same id and
            // cannot add it twice.
            DialogSaveButton(
              label: 'Add',
              validate: () {
                final startInstant = clock.instant(start);
                final endInstant = clock.instant(end);
                return !clock.wall(startInstant).isAtSameMomentAs(start) ||
                        !clock.wall(endInstant).isAtSameMomentAs(end) ||
                        !endInstant.isAfter(startInstant) ||
                        !end.isAfter(start) ||
                        start.year < clock.now.year ||
                        start.year > clock.now.year + 1
                    ? 'Choose valid venue times on a current or upcoming date, with an end after the start.'
                    : null;
              },
              save: () async {
                final assignee = staffId;
                final shiftStart = start, shiftEnd = end;
                final roleLabel = roleLabelController.text.trim();
                if (assignee != null) {
                  final warning = await availabilityWarning(
                    () => container.read(availabilityRepositoryProvider),
                    venueId: venueId,
                    staffId: assignee,
                    start: shiftStart,
                    end: shiftEnd,
                    name: people
                        .where((m) => m.userId == assignee)
                        .map((m) => m.displayName)
                        .firstOrNull,
                  );
                  // Closed while checking: nothing was sent, and nothing should be.
                  if (!context.mounted) return;
                  if (warning != null &&
                      !await confirmDespiteAvailability(context, warning)) {
                    throw const UnknownError(
                      'Choose another time or team member.',
                    );
                  }
                  if (!context.mounted) return;
                }
                try {
                  await container.read(schedulesRepositoryProvider).createShift(
                        requestId: requestId,
                        venueId: venueId,
                        staffId: assignee,
                        roleLabel: roleLabel.isEmpty ? null : roleLabel,
                        startTime: clock.instant(shiftStart),
                        endTime: clock.instant(shiftEnd),
                      );
                } on PostgrestException catch (error) {
                  if (error.code == '23505') {
                    container.invalidate(shiftsForVenueProvider(venueId));
                  }
                  throw UnknownError(
                    switch (error.code) {
                      '42501' =>
                        "You don't have permission to schedule shifts here.",
                      '23514' =>
                        'The shift end time must be after its start time.',
                      '23P01' =>
                        'This person already has an overlapping shift.',
                      // An attempt whose reply was lost did save, before the form was changed.
                      '23505' =>
                        'This shift was already saved with the earlier details. Close this form and check the schedule.',
                      _ => 'Something went wrong. Please try again.',
                    },
                  );
                }
                container.invalidate(shiftsForVenueProvider(venueId));
              },
            ),
          ],
        ),
      ),
    );
  }

  /// An AI-suggested time as a venue wall time: a value with an offset or `Z` is an instant and
  /// is converted to the venue's clock; one without is taken to already be the venue's clock.
  DateTime? _suggestedWall(WidgetRef ref, String? raw) {
    final parsed = DateTime.tryParse(raw ?? '');
    if (parsed == null) return null;
    if (parsed.isUtc) return ref.read(venueClockProvider).wall(parsed);
    return DateTime.utc(
      parsed.year,
      parsed.month,
      parsed.day,
      parsed.hour,
      parsed.minute,
    );
  }

  Future<void> _showSuggestDialog(
    BuildContext context,
    WidgetRef ref,
    String venueId,
  ) async {
    final textController = TextEditingController();

    final context_ = await showDialogDisposing<String>(
      disposables: [textController],
      context: context,
      builder: (context) => AlertDialog(
        title: const Text('Suggest shift coverage'),
        content: TextField(
          controller: textController,
          autofocus: true,
          maxLines: 8,
          decoration: const InputDecoration(
            hintText:
                'Describe the roster, target headcount, and any constraints '
                '(time-off requests, required roles)…',
          ),
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.of(context).pop(),
            child: const Text('Cancel'),
          ),
          FilledButton(
            onPressed: () =>
                Navigator.of(context).pop(textController.text.trim()),
            child: const Text('Suggest'),
          ),
        ],
      ),
    );

    if (context_ == null || context_.isEmpty || !context.mounted) return;

    SchedulingSuggestionResult result;
    try {
      result = await ref.read(aiRepositoryProvider).suggestScheduling(
            venueId: venueId,
            context:
                'Today at this venue: ${ref.read(venueClockProvider).now}. Use this year unless specified.\n$context_',
          );
    } on AppError catch (error) {
      if (!context.mounted) return;
      ScaffoldMessenger.of(context)
          .showSnackBar(SnackBar(content: Text(error.message)));
      return;
    }

    if (!context.mounted) return;
    if (result.suggestions.isEmpty) {
      ScaffoldMessenger.of(context).showSnackBar(
        const SnackBar(
          content: Text('No suggestions could be made from that description.'),
        ),
      );
      return;
    }

    await showDialog<void>(
      context: context,
      builder: (dialogContext) => AlertDialog(
        title: const Text('Review suggestions'),
        content: SizedBox(
          width: double.maxFinite,
          child: ListView(
            shrinkWrap: true,
            children: [
              for (final suggestion in result.suggestions)
                ListTile(
                  title: Text('Staff: ${suggestion.staffId}'),
                  subtitle: Text(
                    [
                      if (suggestion.startTime != null &&
                          suggestion.endTime != null)
                        '${suggestion.startTime} → ${suggestion.endTime}',
                      suggestion.reason,
                    ].join('\n'),
                  ),
                  isThreeLine: true,
                  trailing: TextButton(
                    onPressed: () {
                      // The screen that opened this dialog may be gone by now.
                      if (!context.mounted) return;
                      if (_suggestedWall(ref, suggestion.startTime) == null ||
                          _suggestedWall(ref, suggestion.endTime) == null) {
                        ScaffoldMessenger.of(context).showSnackBar(
                          const SnackBar(
                            content: Text(
                              'This suggestion needs explicit shift dates and times. Request a complete suggestion or add the shift manually.',
                            ),
                          ),
                        );
                        return;
                      }
                      Navigator.of(dialogContext).pop();
                      _showAddShiftDialog(
                        context,
                        ref,
                        venueId,
                        prefillStaffId: suggestion.staffId,
                        prefillRoleLabel: suggestion.roleLabel,
                        prefillStart: _suggestedWall(ref, suggestion.startTime),
                        prefillEnd: _suggestedWall(ref, suggestion.endTime),
                      );
                    },
                    child: const Text('Add'),
                  ),
                ),
            ],
          ),
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.of(dialogContext).pop(),
            child: const Text('Close'),
          ),
        ],
      ),
    );
  }
}

/// Display names by user id for the venue's schedule roster (empty until it loads).
Map<String, String> _rosterNames(WidgetRef ref, String venueId) {
  final roster = ref.watch(scheduleRosterForVenueProvider(venueId)).valueOrNull;
  return {
    for (final m in roster ?? const <RosterMember>[])
      m.userId: m.displayName ?? 'Team member',
  };
}

/// Shifts with a swap request being sent, so a second tap does not request another.
final _requestingSwapShiftIds = <String>{};

class _ShiftTile extends ConsumerWidget {
  const _ShiftTile({
    required this.shift,
    required this.currentUserId,
    required this.canManage,
  });

  final Shift shift;
  final String? currentUserId;
  final bool canManage;

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final isMine = currentUserId != null && shift.staffId == currentUserId;
    final clock = ref.watch(venueClockProvider);
    final names = _rosterNames(ref, shift.venueId);

    return ListTile(
      leading: const Icon(Icons.schedule_outlined),
      title: Text(shift.roleLabel ?? 'Shift'),
      subtitle: Text(
        '${clock.formatDateTime(shift.startTime)} → ${clock.formatDateTime(shift.endTime)}'
        '${shift.staffId != null ? '\nStaff: ${names[shift.staffId] ?? 'Team member'}' : '\n(open shift)'}'
        '${shift.status == ShiftStatus.cancelled ? '\nCancelled' : ''}',
      ),
      isThreeLine: true,
      trailing: Row(
        mainAxisSize: MainAxisSize.min,
        children: [
          if (isMine && shift.canSwap(DateTime.now()))
            IconButton(
              icon: const Icon(Icons.swap_horiz_outlined),
              tooltip: 'Request a swap',
              onPressed: () => _requestSwap(context, ref),
            ),
          if (canManage && shift.status != ShiftStatus.cancelled)
            IconButton(
              icon: const Icon(Icons.event_busy_outlined),
              tooltip: 'Remove or cancel shift',
              onPressed: () => _delete(context, ref),
            ),
        ],
      ),
    );
  }

  Future<void> _requestSwap(BuildContext context, WidgetRef ref) async {
    final container = ProviderScope.containerOf(context, listen: false);
    if (!_requestingSwapShiftIds.add(shift.id)) return;
    try {
      await container
          .read(schedulesRepositoryProvider)
          .requestSwap(shiftId: shift.id);
      container.invalidate(shiftSwapsForVenueProvider(shift.venueId));
      if (!context.mounted) return;
      ScaffoldMessenger.of(context).showSnackBar(
        const SnackBar(
          content: Text(
            'Swap requested. Teammates have been notified; a manager approves before it moves.',
          ),
        ),
      );
    } on PostgrestException catch (error) {
      if (!context.mounted) return;
      final message = isEditConflict(error.code)
          ? 'This shift is no longer available to swap.'
          : error.code == '42501'
              ? 'You can only request a swap for your own shift.'
              : 'Something went wrong. Please try again.';
      ScaffoldMessenger.of(context)
          .showSnackBar(SnackBar(content: Text(message)));
    } catch (_) {
      if (!context.mounted) return;
      ScaffoldMessenger.of(context).showSnackBar(
        const SnackBar(
          content: Text('Something went wrong. Please try again.'),
        ),
      );
    } finally {
      _requestingSwapShiftIds.remove(shift.id);
    }
  }

  Future<void> _delete(BuildContext context, WidgetRef ref) async {
    final container = ProviderScope.containerOf(context, listen: false);
    try {
      await container.read(schedulesRepositoryProvider).deleteShift(shift.id);
      container.invalidate(shiftsForVenueProvider(shift.venueId));
      if (!context.mounted) return;
      ScaffoldMessenger.of(context).showSnackBar(
        const SnackBar(
          content: Text(
            'Shift removed locally or marked cancelled. Publish the schedule to sync a connected POS.',
          ),
        ),
      );
    } on PostgrestException catch (error) {
      if (!context.mounted) return;
      final message = error.code == '42501'
          ? "You don't have permission to remove this shift."
          : 'Something went wrong. Please try again.';
      ScaffoldMessenger.of(context)
          .showSnackBar(SnackBar(content: Text(message)));
    } catch (_) {
      if (!context.mounted) return;
      ScaffoldMessenger.of(context).showSnackBar(
        const SnackBar(
          content: Text('Something went wrong. Please try again.'),
        ),
      );
    }
  }
}

/// Whether [userId] can cover [roleLabel]: it is one of their [jobRoles], or they have worked
/// a shift in it at this venue (other than [exceptShiftId]). Lets a manager see when someone
/// offers to take a shift in a role they don't do. Matching ignores case and spaces.
bool coversRole(
  Iterable<Shift> shifts, {
  required String userId,
  required String? roleLabel,
  required String exceptShiftId,
  List<String> jobRoles = const [],
}) {
  final role = roleLabel?.trim().toLowerCase();
  if (role == null || role.isEmpty) return true;
  if (jobRoles.any((r) => r.trim().toLowerCase() == role)) return true;
  return shifts.any(
    (s) =>
        s.id != exceptShiftId &&
        s.staffId == userId &&
        s.roleLabel?.trim().toLowerCase() == role,
  );
}

/// Swaps with an approve, take, reject, withdraw or cancel request in flight, so a second tap
/// does not send it again.
final _busySwapIds = <String>{};

class _SwapTile extends ConsumerWidget {
  const _SwapTile({
    required this.swap,
    required this.currentUserId,
    required this.canManage,
  });

  final ShiftSwap swap;
  final String? currentUserId;
  final bool canManage;

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final isRequester =
        currentUserId != null && swap.requestedBy == currentUserId;
    final claimed = swap.status == ShiftSwapStatus.claimed;
    final isTaker = claimed && swap.acceptedBy == currentUserId;
    final shifts = ref.watch(shiftsForVenueProvider(swap.venueId)).valueOrNull;
    final shift = shifts?.where((s) => s.id == swap.shiftId).firstOrNull;
    final clock = ref.watch(venueClockProvider);
    final names = _rosterNames(ref, swap.venueId);
    final requester = names[swap.requestedBy] ?? 'a teammate';
    final taker = names[swap.acceptedBy] ?? 'A teammate';
    final eligible = shift != null &&
        shift.canSwap(DateTime.now()) &&
        shift.staffId == swap.requestedBy;
    final canTake = !claimed &&
        eligible &&
        !isRequester &&
        currentUserId != null &&
        (swap.offeredTo == null || swap.offeredTo == currentUserId);
    final canDecide = claimed && canManage && !isRequester && eligible;
    // Wait for job roles before warning, so a listed Bartender is never flagged as new.
    final jobRoles = claimed && canManage
        ? ref.watch(venueJobRolesProvider(swap.venueId)).valueOrNull
        : null;
    final newToRole = claimed &&
        shifts != null &&
        shift != null &&
        jobRoles != null &&
        swap.acceptedBy != null &&
        !coversRole(
          shifts,
          userId: swap.acceptedBy!,
          roleLabel: shift.roleLabel,
          exceptShiftId: shift.id,
          jobRoles: jobRoles[swap.acceptedBy] ?? const [],
        );

    final lines = <String>[
      'Requested by $requester',
      shift == null
          ? 'Loading shift details…'
          : '${clock.formatDateTime(shift.startTime)} – ${clock.formatDateTime(shift.endTime)} · ${shift.roleLabel ?? 'Shift'}',
      if (!eligible && shifts != null)
        'This shift is no longer available to swap.'
      else if (claimed)
        isTaker
            ? 'You offered to take it. Waiting for a manager to approve.'
            : '$taker wants to take it. Waiting for a manager to approve.',
    ];

    final actions = <Widget>[
      if (isRequester)
        TextButton(
          onPressed: () => _cancel(context, ref),
          child: const Text('Cancel swap'),
        ),
      if (isTaker)
        TextButton(
          onPressed: () => _reopen(context, ref, withdraw: true),
          child: const Text('Withdraw'),
        ),
      if (canDecide) ...[
        TextButton(
          onPressed: () => _reopen(context, ref, withdraw: false),
          child: const Text('Reject'),
        ),
        // Nobody to approve once the person taking it has deleted their account.
        if (swap.acceptedBy != null)
          FilledButton(
            onPressed: () => _approve(context, ref, taker),
            child: const Text('Approve'),
          ),
      ],
      if (canTake)
        FilledButton(
          onPressed: () => _accept(context, ref),
          child: const Text('Take shift'),
        ),
    ];

    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        ListTile(
          leading: const Icon(Icons.swap_horiz_outlined),
          title: Text(
            !eligible && shifts != null
                ? 'Swap unavailable'
                : claimed
                    ? 'Needs manager approval'
                    : swap.offeredTo != null
                        ? 'Offered to one teammate'
                        : 'Open to anyone',
          ),
          subtitle: Text(lines.join('\n')),
        ),
        if (newToRole && canManage)
          Padding(
            padding: const EdgeInsets.fromLTRB(72, 0, 16, 4),
            child: Row(
              children: [
                Icon(
                  Icons.warning_amber_rounded,
                  size: 16,
                  color: Theme.of(context).colorScheme.error,
                ),
                const SizedBox(width: 6),
                Flexible(
                  child: Text(
                    "$taker isn't listed as a ${shift.roleLabel} and hasn't worked one here before.",
                    style: Theme.of(context).textTheme.bodySmall?.copyWith(
                          color: Theme.of(context).colorScheme.error,
                        ),
                  ),
                ),
              ],
            ),
          ),
        if (actions.isNotEmpty)
          Padding(
            padding: const EdgeInsets.fromLTRB(16, 0, 16, 8),
            child: OverflowBar(
              alignment: MainAxisAlignment.end,
              spacing: 8,
              children: actions,
            ),
          ),
      ],
    );
  }

  void _showChanged(BuildContext context, ProviderContainer container) {
    container.invalidate(shiftSwapsForVenueProvider(swap.venueId));
    if (!context.mounted) return;
    ScaffoldMessenger.of(context).showSnackBar(
      const SnackBar(
        content: Text(
          'This swap changed since you opened it. Check who is taking it now.',
        ),
      ),
    );
  }

  Future<void> _approve(
    BuildContext context,
    WidgetRef ref,
    String taker,
  ) async {
    final container = ProviderScope.containerOf(context, listen: false);
    if (!_busySwapIds.add(swap.id)) return;
    try {
      await container
          .read(schedulesRepositoryProvider)
          .approveSwap(swap.id, claimedBy: swap.acceptedBy!);
      container.invalidate(shiftSwapsForVenueProvider(swap.venueId));
      container.invalidate(shiftsForVenueProvider(swap.venueId));
      if (!context.mounted) return;
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(content: Text('Approved. The shift is now $taker\'s.')),
      );
    } on SwapChanged {
      _showChanged(context, container);
    } on PostgrestException catch (error) {
      if (!context.mounted) return;
      final message = error.code == '23P01'
          ? "They already have a shift at this time, so the swap can't be approved."
          : isEditConflict(error.code)
              ? 'The shift changed since this swap was requested. Ask for a new swap.'
              : error.code == '42501'
                  ? 'This swap can no longer be approved.'
                  : 'Something went wrong. Please try again.';
      ScaffoldMessenger.of(context)
          .showSnackBar(SnackBar(content: Text(message)));
    } catch (_) {
      if (!context.mounted) return;
      ScaffoldMessenger.of(context).showSnackBar(
        const SnackBar(
          content: Text('Something went wrong. Please try again.'),
        ),
      );
    } finally {
      _busySwapIds.remove(swap.id);
      // Also after a refusal: this tile may have been out of date.
      container.invalidate(shiftSwapsForVenueProvider(swap.venueId));
    }
  }

  Future<void> _reopen(
    BuildContext context,
    WidgetRef ref, {
    required bool withdraw,
  }) async {
    final container = ProviderScope.containerOf(context, listen: false);
    if (!_busySwapIds.add(swap.id)) return;
    try {
      await container
          .read(schedulesRepositoryProvider)
          .reopenSwap(swap.id, claimedBy: swap.acceptedBy);
      container.invalidate(shiftSwapsForVenueProvider(swap.venueId));
      if (!context.mounted) return;
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(
          content: Text(
            withdraw
                ? 'Withdrawn. The swap is open to others again.'
                : 'Rejected. The swap is open to others again.',
          ),
        ),
      );
    } on SwapChanged {
      _showChanged(context, container);
    } catch (_) {
      if (!context.mounted) return;
      ScaffoldMessenger.of(context).showSnackBar(
        const SnackBar(
          content: Text('Something went wrong. Please try again.'),
        ),
      );
    } finally {
      _busySwapIds.remove(swap.id);
      // Also after a refusal: this tile may have been out of date.
      container.invalidate(shiftSwapsForVenueProvider(swap.venueId));
    }
  }

  Future<void> _accept(BuildContext context, WidgetRef ref) async {
    final container = ProviderScope.containerOf(context, listen: false);
    final userId = currentUserId;
    if (userId == null) return;
    final confirmed = await showDialog<bool>(
      context: context,
      builder: (dialog) => AlertDialog(
        title: const Text('Take this shift?'),
        content: const Text(
          'A manager has to approve before the shift is yours. Until then it stays with the person who asked for the swap. Overlapping shifts are refused.',
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(dialog, false),
            child: const Text('Back'),
          ),
          FilledButton(
            onPressed: () => Navigator.pop(dialog, true),
            child: const Text('Take shift'),
          ),
        ],
      ),
    );
    if (confirmed != true || !_busySwapIds.add(swap.id)) return;
    try {
      await container
          .read(schedulesRepositoryProvider)
          .acceptSwap(swapId: swap.id, accepterUserId: userId);
      container.invalidate(shiftSwapsForVenueProvider(swap.venueId));
      if (!context.mounted) return;
      ScaffoldMessenger.of(context).showSnackBar(
        const SnackBar(
          content: Text('Sent to your manager for approval.'),
        ),
      );
    } on PostgrestException catch (error) {
      if (!context.mounted) return;
      final message = error.code == '23P01'
          ? 'You already have a shift at this time. Resolve the overlap before accepting.'
          : error.code == '42501' || isEditConflict(error.code)
              ? 'This swap is no longer available to you.'
              : 'Something went wrong. Please try again.';
      ScaffoldMessenger.of(context)
          .showSnackBar(SnackBar(content: Text(message)));
    } catch (_) {
      if (!context.mounted) return;
      ScaffoldMessenger.of(context).showSnackBar(
        const SnackBar(
          content: Text('Something went wrong. Please try again.'),
        ),
      );
    } finally {
      _busySwapIds.remove(swap.id);
      // Also after a refusal: this tile may have been out of date.
      container.invalidate(shiftSwapsForVenueProvider(swap.venueId));
    }
  }

  Future<void> _cancel(BuildContext context, WidgetRef ref) async {
    final container = ProviderScope.containerOf(context, listen: false);
    if (!_busySwapIds.add(swap.id)) return;
    try {
      await container.read(schedulesRepositoryProvider).cancelSwap(swap.id);
      container.invalidate(shiftSwapsForVenueProvider(swap.venueId));
    } catch (_) {
      if (!context.mounted) return;
      ScaffoldMessenger.of(context).showSnackBar(
        const SnackBar(
          content: Text('Something went wrong. Please try again.'),
        ),
      );
    } finally {
      _busySwapIds.remove(swap.id);
      // Also after a refusal: this tile may have been out of date.
      container.invalidate(shiftSwapsForVenueProvider(swap.venueId));
    }
  }
}
