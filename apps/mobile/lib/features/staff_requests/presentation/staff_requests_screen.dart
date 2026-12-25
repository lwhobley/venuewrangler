import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:supabase_flutter/supabase_flutter.dart';
import 'package:uuid/uuid.dart';

import '../../../core/auth/auth_providers.dart';
import '../../../core/errors/edit_conflict.dart';
import '../../../core/theme/ops_colors.dart';
import '../../../core/widgets/show_dialog_disposing.dart';
import '../../schedules/application/schedules_providers.dart';
import '../../schedules/domain/shift.dart';
import '../../venues/application/venue_clock.dart';
import '../../venues/application/venues_providers.dart';
import '../application/staff_requests_providers.dart';
import '../domain/staff_request.dart';

class StaffRequestsScreen extends ConsumerWidget {
  const StaffRequestsScreen({super.key});

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final venue = ref.watch(activeVenueProvider);
    if (venue == null) {
      return const Scaffold(
        body: Center(
          child: Text('No venue selected.'),
        ),
      );
    }

    final requestsAsync = ref.watch(staffRequestsForVenueProvider(venue.id));
    final currentUserId = ref.watch(currentUserIdProvider);

    return Scaffold(
      appBar: AppBar(
        title: const Text('Staff Requests'),
      ),
      body: RefreshIndicator(
        onRefresh: () =>
            ref.refresh(staffRequestsForVenueProvider(venue.id).future),
        child: requestsAsync.when(
          loading: () => const Center(
            child: CircularProgressIndicator(),
          ),
          error: (error, _) => Center(
            child: Column(
              mainAxisSize: MainAxisSize.min,
              children: [
                const Text('Could not load staff requests.'),
                const SizedBox(height: 12),
                OutlinedButton(
                  onPressed: () =>
                      ref.invalidate(staffRequestsForVenueProvider(venue.id)),
                  child: const Text('Retry'),
                ),
              ],
            ),
          ),
          data: (requests) {
            if (requests.isEmpty) {
              return LayoutBuilder(
                builder: (context, constraints) => SingleChildScrollView(
                  physics: const AlwaysScrollableScrollPhysics(),
                  child: ConstrainedBox(
                    constraints:
                        BoxConstraints(minHeight: constraints.maxHeight),
                    child: const Center(
                      child: Text('No staff requests yet.'),
                    ),
                  ),
                ),
              );
            }

            return ListView.separated(
              padding: const EdgeInsets.symmetric(vertical: 8),
              itemCount: requests.length,
              separatorBuilder: (_, __) => const Divider(height: 1),
              itemBuilder: (context, index) {
                final request = requests[index];
                return _StaffRequestTile(
                  request: request,
                  isOwner: request.userId == currentUserId,
                );
              },
            );
          },
        ),
      ),
      floatingActionButton: FloatingActionButton.extended(
        onPressed: () => _showCreateRequestDialog(context, ref, venue.id),
        icon: const Icon(Icons.add),
        label: const Text('New Request'),
      ),
    );
  }

  void _showCreateRequestDialog(
    BuildContext context,
    WidgetRef ref,
    String venueId,
  ) {
    showDialog<void>(
      context: context,
      builder: (context) => _CreateStaffRequestDialog(venueId: venueId),
    );
  }
}

/// Requests with a cancel or review in flight, so a second tap does not send another.
final _busyRequestIds = <String>{};

class _StaffRequestTile extends ConsumerWidget {
  const _StaffRequestTile({
    required this.request,
    required this.isOwner,
  });

  final StaffRequest request;
  final bool isOwner;

  Tone _statusTone() {
    return switch (request.status) {
      StaffRequestStatus.pending => Tone.warning,
      StaffRequestStatus.approved => Tone.success,
      StaffRequestStatus.denied => Tone.danger,
      StaffRequestStatus.cancelled => Tone.neutral,
    };
  }

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final statusColor = context.ops.of(_statusTone()).fg;
    // The server lets only an organization owner decide their own request.
    final canReview = (ref.watch(canManageActiveVenueProvider).valueOrNull ??
            false) &&
        (!isOwner ||
            ref.watch(myVenueRoleProvider).valueOrNull == 'organization_owner');

    return ListTile(
      leading: CircleAvatar(
        backgroundColor: statusColor.withValues(alpha: 0.15),
        child: Icon(
          _kindIcon(request.kind),
          color: statusColor,
          size: 20,
        ),
      ),
      title: Text(request.title),
      subtitle: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Text(
            ref
                    .watch(scheduleRosterForVenueProvider(request.venueId))
                    .valueOrNull
                    ?.where((m) => m.userId == request.userId)
                    .firstOrNull
                    ?.displayName ??
                'Team member',
          ),
          if (request.requestedShiftId != null)
            Text(
              ref
                      .watch(shiftsForVenueProvider(request.venueId))
                      .valueOrNull
                      ?.where((s) => s.id == request.requestedShiftId)
                      .map(
                        (s) =>
                            '${ref.watch(venueClockProvider).formatDateTime(s.startTime)} - ${s.roleLabel ?? 'Shift'}',
                      )
                      .firstOrNull ??
                  'Shift details unavailable',
            ),
          Text(
            '${request.kind.displayLabel} • ${request.status.displayLabel}',
            style: Theme.of(context)
                .textTheme
                .labelLarge
                ?.copyWith(color: statusColor),
          ),
          if (request.details.isNotEmpty) Text(request.details),
          if (request.requestedRangeStart != null)
            Text(
              'Dates: ${request.requestedRangeStart}'
              '${request.requestedRangeEnd != null ? ' – ${request.requestedRangeEnd}' : ''}',
            ),
          if (request.responseNotes != null &&
              request.responseNotes!.isNotEmpty)
            Text(
              'Response: ${request.responseNotes}',
              style: const TextStyle(fontStyle: FontStyle.italic),
            ),
        ],
      ),
      isThreeLine: true,
      trailing: request.isPending
          ? Row(
              mainAxisSize: MainAxisSize.min,
              children: [
                if (isOwner)
                  TextButton(
                    onPressed: () => _cancelRequest(context, ref),
                    child: const Text('Cancel'),
                  ),
                if (canReview)
                  PopupMenuButton<String>(
                    onSelected: (action) {
                      if (action == 'approve') {
                        _reviewRequest(
                          context,
                          ref,
                          StaffRequestStatus.approved,
                        );
                      } else if (action == 'deny') {
                        _reviewRequest(context, ref, StaffRequestStatus.denied);
                      }
                    },
                    itemBuilder: (context) => [
                      const PopupMenuItem(
                        value: 'approve',
                        child: Text('Approve'),
                      ),
                      const PopupMenuItem(
                        value: 'deny',
                        child: Text('Deny'),
                      ),
                    ],
                  ),
              ],
            )
          : null,
    );
  }

  IconData _kindIcon(StaffRequestKind kind) {
    return switch (kind) {
      StaffRequestKind.addShift => Icons.add_circle_outline,
      StaffRequestKind.dropShift => Icons.remove_circle_outline,
      StaffRequestKind.timeOff => Icons.beach_access_outlined,
      StaffRequestKind.shiftSwap => Icons.swap_horiz_outlined,
      StaffRequestKind.openShift => Icons.event_available_outlined,
      StaffRequestKind.sickLeave => Icons.healing_outlined,
      StaffRequestKind.timeCorrection => Icons.access_time_outlined,
      StaffRequestKind.other => Icons.help_outline,
    };
  }

  Future<void> _cancelRequest(BuildContext context, WidgetRef ref) async {
    final container = ProviderScope.containerOf(context, listen: false);
    if (!_busyRequestIds.add(request.id)) return;
    try {
      await container
          .read(staffRequestsRepositoryProvider)
          .cancelRequest(request.id);
      container.invalidate(staffRequestsForVenueProvider(request.venueId));
    } catch (error) {
      // Any failure (permission, constraint, or network) must surface; silence would leave the
      // person unsure whether the cancel happened.
      if (!context.mounted) return;
      final message = error is PostgrestException && error.code == '42501'
          ? 'You do not have permission to cancel this request.'
          : 'Could not cancel request. Please try again.';
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(content: Text(message)),
      );
    } finally {
      _busyRequestIds.remove(request.id);
    }
  }

  Future<void> _reviewRequest(
    BuildContext context,
    WidgetRef ref,
    StaffRequestStatus status,
  ) async {
    final container = ProviderScope.containerOf(context, listen: false);
    final notesController = TextEditingController();
    final shouldProceed = await showDialogDisposing<bool>(
      disposables: [notesController],
      context: context,
      builder: (context) => AlertDialog(
        title: Text('${status.displayLabel} Request'),
        content: TextField(
          controller: notesController,
          decoration: const InputDecoration(
            labelText: 'Response notes (optional)',
          ),
          maxLines: 2,
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.of(context).pop(false),
            child: const Text('Cancel'),
          ),
          FilledButton(
            onPressed: () => Navigator.of(context).pop(true),
            child: Text(status.displayLabel),
          ),
        ],
      ),
    );

    if (shouldProceed != true) return;
    if (!context.mounted) return;
    if (!_busyRequestIds.add(request.id)) return;

    try {
      await container.read(staffRequestsRepositoryProvider).reviewRequest(
            requestId: request.id,
            status: status,
            responseNotes: notesController.text.trim(),
          );
      container.invalidate(staffRequestsForVenueProvider(request.venueId));
    } catch (error) {
      if (!context.mounted) return;
      final code = error is PostgrestException ? error.code : null;
      final message = switch (code) {
        '42501' => 'You do not have permission to review staff requests.',
        '23P01' =>
          'They already have a shift at this time, so this request cannot be approved.',
        _ when isEditConflict(code) =>
          'The shift changed since this request was made. Check the schedule, then ask for a new request.',
        '22023' =>
          'This request has no shift to change. Deny it, then ask for a new request.',
        _ => 'Could not review request. Please try again.',
      };
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(content: Text(message)),
      );
    } finally {
      _busyRequestIds.remove(request.id);
    }
  }
}

class _CreateStaffRequestDialog extends ConsumerStatefulWidget {
  const _CreateStaffRequestDialog({required this.venueId});

  final String venueId;

  @override
  ConsumerState<_CreateStaffRequestDialog> createState() =>
      _CreateStaffRequestDialogState();
}

class _CreateStaffRequestDialogState
    extends ConsumerState<_CreateStaffRequestDialog> {
  final _formKey = GlobalKey<FormState>();
  StaffRequestKind _kind = StaffRequestKind.timeOff;
  final _titleController = TextEditingController();
  final _detailsController = TextEditingController();
  final _requestId = const Uuid().v4();
  DateTime? _startDate;
  DateTime? _endDate;
  String? _selectedShiftId;
  bool _submitting = false;

  @override
  void dispose() {
    _titleController.dispose();
    _detailsController.dispose();
    super.dispose();
  }

  Future<void> _pickDate({required bool isStart}) async {
    final initial = (isStart ? _startDate : _endDate) ?? DateTime.now();
    final picked = await showDatePicker(
      context: context,
      initialDate: initial,
      firstDate: DateTime.now().subtract(const Duration(days: 1)),
      lastDate: DateTime.now().add(const Duration(days: 365)),
    );
    if (picked == null || !mounted) return;
    setState(() {
      if (isStart) {
        _startDate = picked;
      } else {
        _endDate = picked;
      }
    });
  }

  String _formatDate(DateTime date) =>
      '${date.year.toString().padLeft(4, '0')}-${date.month.toString().padLeft(2, '0')}-${date.day.toString().padLeft(2, '0')}';

  Future<void> _submit() async {
    if (!_formKey.currentState!.validate()) return;
    if (_needsShift && _selectedShiftId == null) {
      ScaffoldMessenger.of(context).showSnackBar(
        const SnackBar(content: Text('Choose the shift for this request.')),
      );
      return;
    }

    setState(() => _submitting = true);
    try {
      await ref.read(staffRequestsRepositoryProvider).createRequest(
            requestId: _requestId,
            venueId: widget.venueId,
            kind: _kind,
            title: _titleController.text.trim(),
            details: _detailsController.text.trim(),
            requestedRangeStart:
                _startDate == null ? null : _formatDate(_startDate!),
            requestedRangeEnd: _endDate == null ? null : _formatDate(_endDate!),
            requestedShiftId: _needsShift ? _selectedShiftId : null,
          );
      if (!mounted) return;
      ref.invalidate(staffRequestsForVenueProvider(widget.venueId));
      Navigator.of(context).pop();
    } catch (error) {
      // Reset on every failure so the form is usable again (network errors included).
      if (!mounted) return;
      setState(() => _submitting = false);
      final message = error is PostgrestException && error.code == '42501'
          ? 'You do not have permission to submit requests for this venue.'
          : 'Could not submit request. Please try again.';
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(content: Text(message)),
      );
    }
  }

  bool get _needsShift =>
      _kind == StaffRequestKind.addShift ||
      _kind == StaffRequestKind.dropShift ||
      _kind == StaffRequestKind.openShift;

  @override
  Widget build(BuildContext context) {
    return AlertDialog(
      title: const Text('New Staff Request'),
      content: SingleChildScrollView(
        child: Form(
          key: _formKey,
          child: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              DropdownButtonFormField<StaffRequestKind>(
                initialValue: _kind,
                decoration: const InputDecoration(labelText: 'Request Type'),
                items: StaffRequestKind.values.map((k) {
                  return DropdownMenuItem(
                    value: k,
                    child: Text(k.displayLabel),
                  );
                }).toList(),
                onChanged: (val) {
                  if (val != null) {
                    setState(() {
                      _kind = val;
                      _selectedShiftId = null;
                    });
                  }
                },
              ),
              if (_needsShift) ...[
                const SizedBox(height: 12),
                Builder(
                  builder: (context) {
                    final userId = ref.watch(currentUserIdProvider);
                    final shifts = ref
                            .watch(shiftsForVenueProvider(widget.venueId))
                            .valueOrNull ??
                        const <Shift>[];
                    final choices = shifts.where(
                      (shift) =>
                          shift.status == ShiftStatus.scheduled &&
                          shift.startTime.isAfter(DateTime.now()) &&
                          (_kind == StaffRequestKind.addShift
                              ? shift.staffId == null
                              : shift.staffId == userId),
                    );
                    return DropdownButtonFormField<String>(
                      initialValue: _selectedShiftId,
                      decoration: const InputDecoration(labelText: 'Shift'),
                      items: [
                        for (final shift in choices)
                          DropdownMenuItem(
                            value: shift.id,
                            child: Text(
                              '${ref.watch(venueClockProvider).formatDateTime(shift.startTime)} · ${shift.roleLabel ?? 'Shift'}',
                            ),
                          ),
                      ],
                      onChanged: (value) => setState(
                        () => _selectedShiftId = value,
                      ),
                    );
                  },
                ),
              ],
              const SizedBox(height: 12),
              TextFormField(
                controller: _titleController,
                decoration: const InputDecoration(
                  labelText: 'Title',
                  hintText: 'e.g. Time off for doctor appointment',
                ),
                validator: (val) => (val == null || val.trim().isEmpty)
                    ? 'Title is required'
                    : null,
              ),
              const SizedBox(height: 12),
              TextFormField(
                controller: _detailsController,
                decoration: const InputDecoration(
                  labelText: 'Details (optional)',
                ),
                maxLines: 2,
              ),
              const SizedBox(height: 12),
              ListTile(
                contentPadding: EdgeInsets.zero,
                title: const Text('Start date (optional)'),
                subtitle: Text(
                  _startDate == null ? 'Not set' : _formatDate(_startDate!),
                ),
                trailing: const Icon(Icons.edit_calendar_outlined),
                onTap: () => _pickDate(isStart: true),
              ),
              ListTile(
                contentPadding: EdgeInsets.zero,
                title: const Text('End date (optional)'),
                subtitle:
                    Text(_endDate == null ? 'Not set' : _formatDate(_endDate!)),
                trailing: const Icon(Icons.edit_calendar_outlined),
                onTap: () => _pickDate(isStart: false),
              ),
            ],
          ),
        ),
      ),
      actions: [
        TextButton(
          onPressed: _submitting ? null : () => Navigator.of(context).pop(),
          child: const Text('Cancel'),
        ),
        FilledButton(
          onPressed: _submitting ? null : _submit,
          child: _submitting
              ? const SizedBox(
                  width: 16,
                  height: 16,
                  child: CircularProgressIndicator(strokeWidth: 2),
                )
              : const Text('Submit'),
        ),
      ],
    );
  }
}
