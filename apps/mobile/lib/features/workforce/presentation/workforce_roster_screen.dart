import '../../../core/widgets/dialog_save_button.dart';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:supabase_flutter/supabase_flutter.dart';

import '../../../core/errors/app_error.dart';
import '../../../core/auth/auth_providers.dart';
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
                                  ),
                                  title: Text(
                                    member.displayName ?? '(no name set)',
                                  ),
                                  subtitle:
                                      Text(member.role.replaceAll('_', ' ')),
                                  trailing: canManageEmployeeDetails(
                                            actorRole,
                                            member.role,
                                          ) ||
                                          actorId == member.userId
                                      ? const Icon(Icons.chevron_right)
                                      : null,
                                  onTap: canManageEmployeeDetails(
                                            actorRole,
                                            member.role,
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
                                                    ),
                                                  ),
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
              onPressed: () => Navigator.of(context).pop(false),
              child: const Text('Cancel'),
            ),
            DialogSaveButton(
              label: 'Invite',
              validate: () => !emailController.text.contains('@')
                  ? 'Enter a valid email'
                  : null,
              save: () async {
                await container.read(workforceRepositoryProvider).createInvite(
                      venueId: venueId,
                      email: emailController.text.trim(),
                      role: role,
                    );
                container.invalidate(invitesForVenueProvider(venueId));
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
    } on PostgrestException catch (_) {
      if (!context.mounted) return;
      ScaffoldMessenger.of(context).showSnackBar(
        const SnackBar(
          content: Text("You don't have permission to revoke this invite."),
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
