import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:uuid/uuid.dart';

import '../../../core/widgets/dialog_save_button.dart';
import '../../../core/widgets/show_dialog_disposing.dart';
import '../../venues/application/venue_clock.dart';
import '../application/crm_providers.dart';
import '../domain/crm_lead.dart';

/// A lead's full record: notes (immutable once added) and the automatically-logged activity
/// trail (status changes, notes) — both written by DB triggers in crm_schema.sql, not by this
/// screen directly beyond the initial insert.
class CrmLeadDetailScreen extends ConsumerWidget {
  const CrmLeadDetailScreen({super.key, required this.lead});

  final CrmLead lead;

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final notesAsync = ref.watch(crmNotesProvider(lead.id));
    final activityAsync = ref.watch(crmActivityProvider(lead.id));
    final clock = ref.watch(venueClockProvider);

    return DefaultTabController(
      length: 2,
      child: Scaffold(
        appBar: AppBar(
          title: Text(lead.fullName),
          bottom:
              const TabBar(tabs: [Tab(text: 'Notes'), Tab(text: 'Activity')]),
        ),
        floatingActionButton: FloatingActionButton(
          onPressed: () => _showAddNoteDialog(context, ref),
          child: const Icon(Icons.add_comment_outlined),
        ),
        body: Column(
          children: [
            _LeadSummaryCard(lead: lead),
            Expanded(
              child: TabBarView(
                children: [
                  notesAsync.when(
                    loading: () =>
                        const Center(child: CircularProgressIndicator()),
                    error: (_, __) =>
                        const Center(child: Text('Could not load notes.')),
                    data: (notes) => notes.isEmpty
                        ? const Center(child: Text('No notes yet.'))
                        : ListView(
                            children: [
                              for (final note in notes)
                                ListTile(
                                  leading:
                                      const Icon(Icons.sticky_note_2_outlined),
                                  title: Text(note.text),
                                  subtitle: Text(
                                    clock.formatDateTime(note.createdAt),
                                  ),
                                ),
                            ],
                          ),
                  ),
                  activityAsync.when(
                    loading: () =>
                        const Center(child: CircularProgressIndicator()),
                    error: (_, __) =>
                        const Center(child: Text('Could not load activity.')),
                    data: (activity) => activity.isEmpty
                        ? const Center(child: Text('No activity recorded yet.'))
                        : ListView(
                            children: [
                              for (final entry in activity)
                                ListTile(
                                  leading: Icon(_iconForKind(entry.kind)),
                                  title: Text(_labelForKind(entry.kind)),
                                  subtitle: Text(
                                    [
                                      if (entry.detail != null) entry.detail!,
                                      clock.formatDateTime(entry.createdAt),
                                    ].join(' · '),
                                  ),
                                ),
                            ],
                          ),
                  ),
                ],
              ),
            ),
          ],
        ),
      ),
    );
  }

  IconData _iconForKind(String kind) => switch (kind) {
        'status_changed' => Icons.swap_horiz,
        'note_added' => Icons.sticky_note_2_outlined,
        'beo_status_changed' => Icons.event_note_outlined,
        _ => Icons.circle_outlined,
      };

  String _labelForKind(String kind) => switch (kind) {
        'status_changed' => 'Status changed',
        'note_added' => 'Note added',
        'beo_status_changed' => 'BEO status changed',
        _ => kind,
      };

  Future<void> _showAddNoteDialog(BuildContext context, WidgetRef ref) async {
    final container = ProviderScope.containerOf(context, listen: false);
    final controller = TextEditingController();
    final requestId = const Uuid().v4();
    await showDialogDisposing<bool>(
      disposables: [controller],
      context: context,
      builder: (context) => AlertDialog(
        title: const Text('Add note'),
        content:
            TextField(controller: controller, autofocus: true, maxLines: 4),
        actions: [
          TextButton(
            onPressed: () => Navigator.of(context).maybePop(),
            child: const Text('Cancel'),
          ),
          DialogSaveButton(
            label: 'Add',
            validate: () =>
                controller.text.trim().isEmpty ? 'Note is required' : null,
            save: () async {
              await container.read(crmRepositoryProvider).addNote(
                    requestId: requestId,
                    venueId: lead.venueId,
                    leadId: lead.id,
                    text: controller.text.trim(),
                  );
              container.invalidate(crmNotesProvider(lead.id));
              container.invalidate(crmActivityProvider(lead.id));
            },
          ),
        ],
      ),
    );
  }
}

class _LeadSummaryCard extends ConsumerStatefulWidget {
  const _LeadSummaryCard({required this.lead});

  final CrmLead lead;

  @override
  ConsumerState<_LeadSummaryCard> createState() => _LeadSummaryCardState();
}

class _LeadSummaryCardState extends ConsumerState<_LeadSummaryCard> {
  late String _status = widget.lead.status;

  /// A status change is in flight; another selection must not race it.
  bool _saving = false;

  @override
  void didUpdateWidget(covariant _LeadSummaryCard oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.lead.id != widget.lead.id) _status = widget.lead.status;
  }

  @override
  Widget build(BuildContext context) {
    final lead = widget.lead;
    return Card(
      margin: const EdgeInsets.all(12),
      child: Padding(
        padding: const EdgeInsets.all(12),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Row(
              children: [
                Expanded(
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      if (lead.company != null) Text(lead.company!),
                      if (lead.email != null) Text(lead.email!),
                      if (lead.phone != null) Text(lead.phone!),
                    ],
                  ),
                ),
                DropdownButton<String>(
                  value: _status,
                  items: [
                    for (final status in CrmLead.statuses)
                      DropdownMenuItem(value: status, child: Text(status)),
                  ],
                  onChanged: (value) async {
                    final container =
                        ProviderScope.containerOf(context, listen: false);
                    if (value == null || value == _status || _saving) return;
                    setState(() => _saving = true);
                    try {
                      await container
                          .read(crmRepositoryProvider)
                          .updateLeadStatus(leadId: lead.id, status: value);
                      if (mounted) setState(() => _status = value);
                      container.invalidate(crmLeadsProvider(lead.venueId));
                      container.invalidate(crmActivityProvider(lead.id));
                    } catch (_) {
                      if (context.mounted) {
                        ScaffoldMessenger.of(context).showSnackBar(
                          const SnackBar(
                            content: Text('Could not update status.'),
                          ),
                        );
                      }
                    } finally {
                      if (mounted) setState(() => _saving = false);
                    }
                  },
                ),
              ],
            ),
            if (lead.estimatedValueCents != null)
              Padding(
                padding: const EdgeInsets.only(top: 8),
                child: Text(
                  'Estimated value: \$${(lead.estimatedValueCents! / 100).toStringAsFixed(2)}',
                ),
              ),
          ],
        ),
      ),
    );
  }
}
