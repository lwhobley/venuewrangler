import 'dart:async';

import '../../../core/widgets/dialog_save_button.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:supabase_flutter/supabase_flutter.dart';

import '../../../core/errors/app_error.dart';
import '../../../core/auth/auth_providers.dart';
import '../../../core/auth/mfa_step_up.dart';
import '../../../core/widgets/show_dialog_disposing.dart';
import '../../ai/application/ai_providers.dart';
import '../../ai/domain/ai_models.dart';
import '../../schedules/application/schedules_providers.dart';
import '../../venues/application/venues_providers.dart';
import '../application/workforce_providers.dart';
import '../domain/workforce_models.dart';
import '../domain/employee_hr_profile.dart';
import 'employee_profile_widgets.dart';
import '../../../core/privacy/screen_security.dart';

/// Team identity, HR profiles, and invitations for the active venue.
class WorkforceRosterScreen extends ConsumerWidget {
  const WorkforceRosterScreen({super.key});

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final venue = ref.watch(activeVenueProvider);
    if (venue == null) {
      return const Scaffold(body: Center(child: Text('No venue selected.')));
    }

    final canManage =
        ref.watch(canManageActiveVenueProvider).valueOrNull ?? false;
    final rosterAsync = ref.watch(
      canManage
          ? rosterForVenueProvider(venue.id)
          : scheduleRosterForVenueProvider(venue.id),
    );
    final invitesAsync =
        canManage ? ref.watch(invitesForVenueProvider(venue.id)) : null;
    final actorRole = ref.watch(myVenueRoleProvider).valueOrNull;
    final actorId = ref.watch(currentUserIdProvider);

    return SecureScreen(
      child: Scaffold(
        appBar: AppBar(
          title: const Text('Team Management'),
          actions: [
            if (canManage)
              IconButton(
                tooltip: 'Import staff',
                icon: const Icon(Icons.upload_file_outlined),
                onPressed: () => _showImportDialog(context, ref, venue.id),
              ),
          ],
        ),
        body: RefreshIndicator(
          onRefresh: () {
            if (canManage) {
              return Future.wait([
                ref.refresh(rosterForVenueProvider(venue.id).future),
                ref.refresh(invitesForVenueProvider(venue.id).future),
                ref.refresh(staffPinStatusForVenueProvider(venue.id).future),
              ]);
            }
            return ref.refresh(scheduleRosterForVenueProvider(venue.id).future);
          },
          child: ListView(
            padding: const EdgeInsets.fromLTRB(16, 8, 16, 24),
            physics: const AlwaysScrollableScrollPhysics(),
            children: [
              const _SectionHeader('Roster'),
              rosterAsync.when(
                loading: () => const Padding(
                  padding: EdgeInsets.all(16),
                  child: Center(child: CircularProgressIndicator()),
                ),
                error: (_, __) =>
                    const ListTile(title: Text('Could not load roster.')),
                data: (roster) => roster.isEmpty
                    ? const ListTile(title: Text('No roster members yet.'))
                    : Column(
                        children: [
                          for (final member in roster)
                            Padding(
                              padding: const EdgeInsets.only(bottom: 6),
                              child: Card(
                                child: ListTile(
                                  leading: StaffAvatar(
                                    profileKey: (
                                      venueId: venue.id,
                                      userId: member.userId
                                    ),
                                    name: member.displayName ?? 'Team member',
                                    fromVenuePhotos: true,
                                  ),
                                  title: Text(
                                    member.displayName ?? '(no name set)',
                                  ),
                                  subtitle:
                                      Text(member.role.replaceAll('_', ' ')),
                                  trailing: canManageEmployeeDetails(
                                            actorRole,
                                            member.role,
                                            isSelf: actorId == member.userId,
                                          ) ||
                                          actorId == member.userId
                                      ? const Icon(Icons.chevron_right)
                                      : null,
                                  onTap: canManageEmployeeDetails(
                                            actorRole,
                                            member.role,
                                            isSelf: actorId == member.userId,
                                          ) ||
                                          actorId == member.userId
                                      ? () => showModalBottomSheet<void>(
                                            context: context,
                                            isScrollControlled: true,
                                            useSafeArea: true,
                                            builder: (context) => SizedBox(
                                              height: MediaQuery.sizeOf(context)
                                                      .height *
                                                  .85,
                                              child: ListView(
                                                padding:
                                                    const EdgeInsets.all(16),
                                                children: [
                                                  Text(
                                                    member.displayName ??
                                                        'Team member',
                                                    style: Theme.of(context)
                                                        .textTheme
                                                        .titleLarge,
                                                  ),
                                                  const SizedBox(height: 16),
                                                  Center(
                                                    child: StaffAvatar(
                                                      profileKey: (
                                                        venueId: venue.id,
                                                        userId: member.userId
                                                      ),
                                                      name:
                                                          member.displayName ??
                                                              'Team member',
                                                      radius: 40,
                                                      fromVenuePhotos: true,
                                                    ),
                                                  ),
                                                  const SizedBox(height: 12),
                                                  ProfilePhotoButton(
                                                    profileKey: (
                                                      venueId: venue.id,
                                                      userId: member.userId
                                                    ),
                                                    organizationId:
                                                        venue.organizationId,
                                                  ),
                                                  const SizedBox(height: 16),
                                                  EmployeeHrCard(
                                                    profileKey: (
                                                      venueId: venue.id,
                                                      userId: member.userId
                                                    ),
                                                    name: member.displayName ??
                                                        'Team member',
                                                    manageEmployment:
                                                        canManageEmployeeDetails(
                                                      actorRole,
                                                      member.role,
                                                      isSelf: actorId ==
                                                          member.userId,
                                                    ),
                                                  ),
                                                  if (canManageEmployeeDetails(
                                                        actorRole,
                                                        member.role,
                                                        isSelf: actorId ==
                                                            member.userId,
                                                      ) &&
                                                      !isOrganizationLevelRole(
                                                        member.role,
                                                      )) ...[
                                                    const SizedBox(height: 16),
                                                    _StaffLoginPinCard(
                                                      venueId: venue.id,
                                                      userId: member.userId,
                                                      staffName:
                                                          member.displayName ??
                                                              'Team member',
                                                    ),
                                                  ],
                                                ],
                                              ),
                                            ),
                                          )
                                      : null,
                                ),
                              ),
                            ),
                        ],
                      ),
              ),
              if (canManage) ...[
                const Divider(),
                const _SectionHeader('Pending invites'),
                invitesAsync!.when(
                  loading: () => const Padding(
                    padding: EdgeInsets.all(16),
                    child: Center(child: CircularProgressIndicator()),
                  ),
                  error: (_, __) =>
                      const ListTile(title: Text('Could not load invites.')),
                  data: (invites) {
                    final pending = invites
                        .where(
                          (invite) =>
                              invite.status == InviteStatus.pending ||
                              invite.status == InviteStatus.expired,
                        )
                        .toList();
                    if (pending.isEmpty) {
                      return const ListTile(title: Text('No pending invites.'));
                    }
                    return Column(
                      children: [
                        for (final invite in pending)
                          ListTile(
                            leading: const Icon(Icons.mail_outline),
                            title: Text(invite.email),
                            subtitle: Text(
                              invite.status == InviteStatus.expired
                                  ? 'Expired - invite again to send a fresh email'
                                  : invite.role.label,
                            ),
                            trailing: TextButton(
                              onPressed: invite.status == InviteStatus.expired
                                  ? () => _showInviteDialog(
                                        context,
                                        ref,
                                        venue.id,
                                        prefillEmail: invite.email,
                                      )
                                  : () => _revokeInvite(
                                        context,
                                        ref,
                                        invite.id,
                                        venue.id,
                                      ),
                              child: Text(
                                invite.status == InviteStatus.expired
                                    ? 'Resend'
                                    : 'Revoke',
                              ),
                            ),
                          ),
                      ],
                    );
                  },
                ),
              ],
            ],
          ),
        ),
        bottomNavigationBar: canManage
            ? SafeArea(
                top: false,
                child: Padding(
                  padding: const EdgeInsets.all(16),
                  child: FilledButton.icon(
                    onPressed: () => _showInviteDialog(context, ref, venue.id),
                    icon: const Icon(Icons.person_add_alt_outlined),
                    label: const Text('Add New Staff'),
                  ),
                ),
              )
            : null,
      ),
    );
  }

  Future<void> _showInviteDialog(
    BuildContext context,
    WidgetRef ref,
    String venueId, {
    String? prefillEmail,
  }) async {
    final container = ProviderScope.containerOf(context, listen: false);
    final emailController = TextEditingController(text: prefillEmail);
    var role = WorkforceRole.staff;

    await showDialogDisposing<bool>(
      context: context,
      disposables: [emailController],
      builder: (context) => StatefulBuilder(
        builder: (context, setState) => AlertDialog(
          title: const Text('Invite staff'),
          content: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              TextField(
                controller: emailController,
                autofocus: prefillEmail == null,
                keyboardType: TextInputType.emailAddress,
                decoration: const InputDecoration(labelText: 'Email'),
              ),
              const SizedBox(height: 12),
              DropdownButtonFormField<WorkforceRole>(
                initialValue: role,
                decoration: const InputDecoration(labelText: 'Role'),
                items: [
                  for (final value in WorkforceRole.values)
                    DropdownMenuItem(value: value, child: Text(value.label)),
                ],
                onChanged: (value) => setState(() => role = value ?? role),
              ),
            ],
          ),
          actions: [
            TextButton(
              onPressed: () => Navigator.of(context).maybePop(false),
              child: const Text('Cancel'),
            ),
            DialogSaveButton(
              label: 'Invite',
              validate: () => !emailController.text.contains('@')
                  ? 'Enter a valid email'
                  : null,
              save: () async {
                try {
                  // Inviting needs an authenticator-verified session (403 mfa_required).
                  await runWithMfaStepUp(
                    context,
                    ref,
                    () => container
                        .read(workforceRepositoryProvider)
                        .createInvite(
                          venueId: venueId,
                          email: emailController.text.trim(),
                          role: role,
                        ),
                  );
                } finally {
                  // Some failures (email not sent) still save the invite.
                  container.invalidate(invitesForVenueProvider(venueId));
                }
              },
            ),
          ],
        ),
      ),
    );
  }

  Future<void> _revokeInvite(
    BuildContext context,
    WidgetRef ref,
    String inviteId,
    String venueId,
  ) async {
    final container = ProviderScope.containerOf(context, listen: false);
    try {
      await container.read(workforceRepositoryProvider).revokeInvite(inviteId);
      container.invalidate(invitesForVenueProvider(venueId));
    } on PostgrestException catch (error) {
      if (!context.mounted) return;
      final message = revokeInviteErrorMessage(error.message);
      // A stale row (already accepted/revoked elsewhere) should disappear on refresh.
      container.invalidate(invitesForVenueProvider(venueId));
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(content: Text(message)),
      );
    } catch (_) {
      if (!context.mounted) return;
      ScaffoldMessenger.of(context).showSnackBar(
        const SnackBar(
          content: Text('Could not revoke the invite. Please try again.'),
        ),
      );
    }
  }

  Future<void> _showImportDialog(
    BuildContext context,
    WidgetRef ref,
    String venueId,
  ) async {
    final textController = TextEditingController();

    final pastedText = await showDialogDisposing<String>(
      disposables: [textController],
      context: context,
      builder: (context) => AlertDialog(
        title: const Text('Paste a staff list'),
        content: TextField(
          controller: textController,
          autofocus: true,
          maxLines: 8,
          decoration: const InputDecoration(
            hintText:
                'Paste names/emails/phones copied from a spreadsheet or email…',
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
            child: const Text('Parse'),
          ),
        ],
      ),
    );

    if (pastedText == null || pastedText.isEmpty || !context.mounted) return;

    StaffImportResult result;
    try {
      result = await ref
          .read(aiRepositoryProvider)
          .parseStaffImport(venueId: venueId, pastedText: pastedText);
    } on AppError catch (error) {
      if (!context.mounted) return;
      ScaffoldMessenger.of(context)
          .showSnackBar(SnackBar(content: Text(error.message)));
      return;
    }

    if (!context.mounted) return;
    if (result.staff.isEmpty) {
      ScaffoldMessenger.of(context).showSnackBar(
        const SnackBar(
          content: Text('Nothing could be parsed from that text.'),
        ),
      );
      return;
    }

    await showDialog<void>(
      context: context,
      builder: (dialogContext) => AlertDialog(
        title: const Text('Review parsed staff'),
        content: SizedBox(
          width: double.maxFinite,
          child: ListView(
            shrinkWrap: true,
            children: [
              for (final row in result.staff)
                ListTile(
                  title: Text(row.fullName),
                  subtitle: Text(
                    [
                      if (row.email != null) row.email!,
                      if (row.roleHint != null) row.roleHint!,
                    ].join(' · '),
                  ),
                  trailing: row.email == null
                      ? null
                      : TextButton(
                          onPressed: () {
                            Navigator.of(dialogContext).pop();
                            // The screen that opened this dialog may be gone by now.
                            if (!context.mounted) return;
                            _showInviteDialog(
                              context,
                              ref,
                              venueId,
                              prefillEmail: row.email,
                            );
                          },
                          child: const Text('Invite'),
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

class _SectionHeader extends StatelessWidget {
  const _SectionHeader(this.title);

  final String title;

  @override
  Widget build(BuildContext context) {
    return Padding(
      padding: const EdgeInsets.fromLTRB(16, 16, 16, 4),
      child: Text(title, style: Theme.of(context).textTheme.titleMedium),
    );
  }
}

class _StaffLoginPinCard extends ConsumerStatefulWidget {
  const _StaffLoginPinCard({
    required this.venueId,
    required this.userId,
    required this.staffName,
  });

  final String venueId;
  final String userId;
  final String staffName;

  @override
  ConsumerState<_StaffLoginPinCard> createState() => _StaffLoginPinCardState();
}

class _StaffLoginPinCardState extends ConsumerState<_StaffLoginPinCard> {
  bool _isResetting = false;

  /// How long a copied PIN may stay on the clipboard before it is cleared.
  static const _clipboardLifetime = Duration(seconds: 60);

  /// Resetting replaces a PIN the person may be using right now, so ask first.
  Future<bool> _confirmReset() async {
    final confirmed = await showDialog<bool>(
      context: context,
      builder: (dialogContext) => AlertDialog(
        title: const Text('Reset login PIN?'),
        content: Text(
          "${widget.staffName}'s current PIN stops working immediately. "
          'You will need to give them the new one.',
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.of(dialogContext).pop(false),
            child: const Text('Cancel'),
          ),
          FilledButton(
            onPressed: () => Navigator.of(dialogContext).pop(true),
            child: const Text('Reset PIN'),
          ),
        ],
      ),
    );
    return confirmed ?? false;
  }

  /// Copies [pin] and clears it from the clipboard after [_clipboardLifetime], unless something
  /// else has been copied since.
  Future<void> _copyPinTemporarily(String pin) async {
    await Clipboard.setData(ClipboardData(text: pin));
    unawaited(
      Future<void>.delayed(_clipboardLifetime, () async {
        final current = await Clipboard.getData(Clipboard.kTextPlain);
        if (current?.text == pin) {
          await Clipboard.setData(const ClipboardData(text: ''));
        }
      }).catchError((Object _) {}),
    );
  }

  Future<void> _issueOrResetPin({required bool hasPin}) async {
    if (hasPin && !await _confirmReset()) return;
    if (!mounted) return;
    // The answer may arrive after this screen is closed.
    final container = ProviderScope.containerOf(context, listen: false);
    final venueId = widget.venueId;
    setState(() => _isResetting = true);
    try {
      final pin = await container
          .read(workforceRepositoryProvider)
          .resetStaffLoginPin(venueId: venueId, userId: widget.userId);
      container.invalidate(staffPinStatusForVenueProvider(venueId));
      if (!mounted) return;
      await showDialog<void>(
        context: context,
        // The PIN is shown once: a stray tap outside must not lose it.
        barrierDismissible: false,
        builder: (dialogContext) => AlertDialog(
          title: const Text('Staff 4-digit login PIN'),
          content: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              Text(
                'Share this PIN privately with ${widget.staffName}. For security, it is shown only once.',
              ),
              const SizedBox(height: 16),
              Container(
                padding: const EdgeInsets.symmetric(
                  vertical: 14,
                  horizontal: 16,
                ),
                decoration: BoxDecoration(
                  color: Theme.of(dialogContext)
                      .colorScheme
                      .surfaceContainerHighest,
                  borderRadius: BorderRadius.circular(12),
                ),
                child: SelectableText(
                  pin.split('').join('  '),
                  textAlign: TextAlign.center,
                  style: Theme.of(dialogContext)
                      .textTheme
                      .headlineMedium
                      ?.copyWith(letterSpacing: 4),
                ),
              ),
            ],
          ),
          actions: [
            TextButton.icon(
              onPressed: () async {
                await _copyPinTemporarily(pin);
                if (!dialogContext.mounted) return;
                ScaffoldMessenger.of(dialogContext).showSnackBar(
                  const SnackBar(
                    content: Text(
                      'PIN copied. It is cleared from the clipboard in 1 minute.',
                    ),
                  ),
                );
              },
              icon: const Icon(Icons.copy_outlined, size: 18),
              label: const Text('Copy PIN'),
            ),
            FilledButton(
              onPressed: () => Navigator.of(dialogContext).pop(),
              child: const Text('Done'),
            ),
          ],
        ),
      );
    } on PostgrestException catch (_) {
      if (!mounted) return;
      // Server returns a uniform "forbidden" for all PIN-reset denials (no role oracle).
      ScaffoldMessenger.of(context).showSnackBar(
        const SnackBar(
          content: Text(
            'Could not reset login PIN. Please check your permissions.',
          ),
        ),
      );
    } catch (_) {
      if (!mounted) return;
      ScaffoldMessenger.of(context).showSnackBar(
        const SnackBar(
          content: Text('Could not reset login PIN. Please try again.'),
        ),
      );
    } finally {
      if (mounted) setState(() => _isResetting = false);
    }
  }

  @override
  Widget build(BuildContext context) {
    final pinMapAsync = ref.watch(
      staffPinStatusForVenueProvider(widget.venueId),
    );
    final status = pinMapAsync.valueOrNull?[widget.userId];
    final isEligible = status?.isEligible ?? true;
    // Unknown is not the same as none: issuing a PIN replaces a working one.
    final known = pinMapAsync.hasValue && !pinMapAsync.hasError;

    final String subtitle;
    if (pinMapAsync.isLoading && status == null) {
      subtitle = 'Checking PIN status…';
    } else if (!known) {
      subtitle = 'Could not check their PIN';
    } else if (!isEligible) {
      subtitle =
          'Excluded (organization owner or admin — password sign-in only)';
    } else if (status == null || !status.hasPin) {
      subtitle = 'No PIN assigned yet';
    } else if (status.isLocked) {
      subtitle = 'Locked after 5 failed attempts — reset to unlock';
    } else {
      subtitle = 'Active 4-digit login PIN assigned';
    }

    return Card(
      child: Padding(
        padding: const EdgeInsets.all(16),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            Row(
              children: [
                const Icon(Icons.pin_outlined),
                const SizedBox(width: 8),
                Text(
                  'Staff Login PIN',
                  style: Theme.of(context).textTheme.titleMedium,
                ),
              ],
            ),
            const SizedBox(height: 6),
            Text(
              subtitle,
              style: Theme.of(context).textTheme.bodyMedium,
            ),
            if (!known && !pinMapAsync.isLoading)
              Align(
                alignment: Alignment.centerLeft,
                child: TextButton(
                  onPressed: () => ref.invalidate(
                    staffPinStatusForVenueProvider(widget.venueId),
                  ),
                  child: const Text('Try again'),
                ),
              ),
            if (known && isEligible) ...[
              const SizedBox(height: 12),
              FilledButton.tonalIcon(
                onPressed: _isResetting
                    ? null
                    : () => _issueOrResetPin(
                          hasPin: status?.hasPin == true,
                        ),
                icon: _isResetting
                    ? const SizedBox(
                        width: 16,
                        height: 16,
                        child: CircularProgressIndicator(strokeWidth: 2),
                      )
                    : const Icon(Icons.refresh_outlined),
                label: Text(
                  status?.hasPin == true
                      ? 'Reset 4-digit PIN'
                      : 'Issue 4-digit PIN',
                ),
              ),
            ],
          ],
        ),
      ),
    );
  }
}

/// User-facing text for a `revoke_invite` failure, by the error the RPC raised.
@visibleForTesting
String revokeInviteErrorMessage(String rawMessage) {
  if (rawMessage.contains('invite_not_found')) {
    return 'This invite no longer exists.';
  }
  if (rawMessage.contains('invite_not_pending')) {
    return 'This invite was already accepted or revoked.';
  }
  if (rawMessage.contains('forbidden') ||
      rawMessage.contains('Must be signed in')) {
    return "You don't have permission to revoke this invite.";
  }
  return 'Could not revoke this invite. Please try again.';
}
