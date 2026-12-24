import '../../../core/widgets/show_dialog_disposing.dart';
import '../../venues/application/venue_clock.dart';
import '../../../core/widgets/dialog_save_button.dart';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:uuid/uuid.dart';

import '../../venues/application/venues_providers.dart';
import '../application/crm_providers.dart';
import '../domain/crm_beo.dart';
import '../domain/crm_contract.dart';
import 'crm_lead_detail_screen.dart';
import 'crm_beo_detail_screen.dart';
import 'crm_beo_edit_dialog.dart';

/// CRM: leads, BEOs (banquet event orders), contracts, and a pipeline forecast. Manager-tier
/// only end to end (RLS has no select policy for staff/supervisor on any crm_* table — see
/// crm_schema.sql) — a staff member landing here simply sees empty lists, matching the
/// RLS-is-the-only-boundary convention used throughout this app.
class CrmScreen extends ConsumerWidget {
  const CrmScreen({super.key});

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final venue = ref.watch(activeVenueProvider);
    if (venue == null) {
      return const Scaffold(body: Center(child: Text('No venue selected.')));
    }

    return DefaultTabController(
      length: 4,
      child: Scaffold(
        appBar: AppBar(
          title: const Text('CRM'),
          bottom: const TabBar(
            tabs: [
              Tab(text: 'Leads'),
              Tab(text: 'BEOs'),
              Tab(text: 'Contracts'),
              Tab(text: 'Forecast'),
            ],
          ),
        ),
        body: TabBarView(
          children: [
            _LeadsTab(venueId: venue.id),
            _BeosTab(venueId: venue.id),
            _ContractsTab(venueId: venue.id),
            _ForecastTab(venueId: venue.id),
          ],
        ),
      ),
    );
  }
}

class _LeadsTab extends ConsumerWidget {
  const _LeadsTab({required this.venueId});

  final String venueId;

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final leadsAsync = ref.watch(crmLeadsProvider(venueId));

    return Scaffold(
      floatingActionButton: FloatingActionButton(
        onPressed: () => _showCreateLeadDialog(context, ref),
        child: const Icon(Icons.person_add_alt_1_outlined),
      ),
      body: RefreshIndicator(
        onRefresh: () async => ref.refresh(crmLeadsProvider(venueId).future),
        child: leadsAsync.when(
          loading: () => const Center(child: CircularProgressIndicator()),
          error: (_, __) => Center(
            child: Column(
              mainAxisSize: MainAxisSize.min,
              children: [
                const Text('Could not load leads.'),
                const SizedBox(height: 12),
                OutlinedButton(
                  onPressed: () => ref.invalidate(crmLeadsProvider(venueId)),
                  child: const Text('Retry'),
                ),
              ],
            ),
          ),
          data: (leads) {
            if (leads.isEmpty) {
              return LayoutBuilder(
                builder: (context, constraints) => SingleChildScrollView(
                  physics: const AlwaysScrollableScrollPhysics(),
                  child: SizedBox(
                    height: constraints.maxHeight,
                    child: const Center(child: Text('No leads yet.')),
                  ),
                ),
              );
            }
            return ListView(
              children: [
                for (final lead in leads)
                  ListTile(
                    title: Text(lead.fullName),
                    subtitle: Text(
                      [
                        lead.status,
                        if (lead.company != null) lead.company!,
                      ].join(' · '),
                    ),
                    trailing: lead.estimatedValueCents != null
                        ? Text(
                            '\$${(lead.estimatedValueCents! / 100).toStringAsFixed(2)}',
                          )
                        : null,
                    onTap: () => Navigator.of(context).push(
                      MaterialPageRoute(
                        builder: (_) => CrmLeadDetailScreen(lead: lead),
                      ),
                    ),
                  ),
              ],
            );
          },
        ),
      ),
    );
  }

  Future<void> _showCreateLeadDialog(
    BuildContext context,
    WidgetRef ref,
  ) async {
    final container = ProviderScope.containerOf(context, listen: false);
    final nameController = TextEditingController();
    final emailController = TextEditingController();
    final phoneController = TextEditingController();
    final companyController = TextEditingController();
    final valueController = TextEditingController();
    final requestId = const Uuid().v4();

    await showDialogDisposing<bool>(
      context: context,
      disposables: [
        nameController,
        emailController,
        phoneController,
        companyController,
        valueController,
      ],
      builder: (context) => AlertDialog(
        title: const Text('New lead'),
        content: SingleChildScrollView(
          child: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              TextField(
                controller: nameController,
                autofocus: true,
                decoration: const InputDecoration(labelText: 'Full name'),
              ),
              TextField(
                controller: emailController,
                decoration:
                    const InputDecoration(labelText: 'Email (optional)'),
              ),
              TextField(
                controller: phoneController,
                decoration:
                    const InputDecoration(labelText: 'Phone (optional)'),
              ),
              TextField(
                controller: companyController,
                decoration:
                    const InputDecoration(labelText: 'Company (optional)'),
              ),
              TextField(
                controller: valueController,
                keyboardType:
                    const TextInputType.numberWithOptions(decimal: true),
                decoration: const InputDecoration(
                  labelText: 'Estimated value (optional)',
                  prefixText: r'$',
                ),
              ),
            ],
          ),
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.of(context).maybePop(false),
            child: const Text('Cancel'),
          ),
          DialogSaveButton(
            label: 'Create',
            validate: () => nameController.text.trim().isEmpty
                ? 'Full name is required'
                : valueController.text.trim().isNotEmpty &&
                        parseChargeCents(valueController.text) == null
                    ? 'Enter a positive value, up to 2 decimals'
                    : null,
            save: () async {
              await container.read(crmRepositoryProvider).createLead(
                    requestId: requestId,
                    venueId: venueId,
                    fullName: nameController.text.trim(),
                    email: emailController.text.trim().isEmpty
                        ? null
                        : emailController.text.trim(),
                    phone: phoneController.text.trim().isEmpty
                        ? null
                        : phoneController.text.trim(),
                    company: companyController.text.trim().isEmpty
                        ? null
                        : companyController.text.trim(),
                    estimatedValueCents: parseChargeCents(valueController.text),
                  );
              container.invalidate(crmLeadsProvider(venueId));
              container.invalidate(crmForecastProvider(venueId));
            },
          ),
        ],
      ),
    );
  }
}

class _BeosTab extends ConsumerWidget {
  const _BeosTab({required this.venueId});

  final String venueId;

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final beosAsync = ref.watch(crmBeosProvider(venueId));

    return Scaffold(
      floatingActionButton: FloatingActionButton(
        onPressed: () => _showCreateBeoDialog(context, ref),
        child: const Icon(Icons.event_note_outlined),
      ),
      body: RefreshIndicator(
        onRefresh: () async => ref.refresh(crmBeosProvider(venueId).future),
        child: beosAsync.when(
          loading: () => const Center(child: CircularProgressIndicator()),
          error: (_, __) => const Center(child: Text('Could not load BEOs.')),
          data: (beos) {
            if (beos.isEmpty) {
              return LayoutBuilder(
                builder: (context, constraints) => SingleChildScrollView(
                  physics: const AlwaysScrollableScrollPhysics(),
                  child: SizedBox(
                    height: constraints.maxHeight,
                    child: const Center(child: Text('No BEOs yet.')),
                  ),
                ),
              );
            }
            return ListView(
              children: [
                for (final beo in beos) _BeoTile(beo: beo, venueId: venueId),
              ],
            );
          },
        ),
      ),
    );
  }

  Future<void> _showCreateBeoDialog(BuildContext context, WidgetRef ref) async {
    final container = ProviderScope.containerOf(context, listen: false);
    final clock = container.read(venueClockProvider);
    if (!ensureSupported(context, clock)) return;
    final nameController = TextEditingController();
    final guestCountController = TextEditingController();
    final requestId = const Uuid().v4();
    DateTime? eventDate;

    await showDialogDisposing<bool>(
      context: context,
      disposables: [nameController, guestCountController],
      builder: (context) => StatefulBuilder(
        builder: (context, setState) => AlertDialog(
          title: const Text('New BEO'),
          content: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              TextField(
                controller: nameController,
                autofocus: true,
                decoration: const InputDecoration(labelText: 'Event name'),
              ),
              TextField(
                controller: guestCountController,
                keyboardType: TextInputType.number,
                decoration:
                    const InputDecoration(labelText: 'Guest count (optional)'),
              ),
              ListTile(
                contentPadding: EdgeInsets.zero,
                title: Text(
                  eventDate == null
                      ? 'Event date and start time (optional)'
                      : '${MaterialLocalizations.of(context).formatMediumDate(eventDate!)} '
                          '${MaterialLocalizations.of(context).formatTimeOfDay(TimeOfDay.fromDateTime(eventDate!))}',
                ),
                trailing: const Icon(Icons.calendar_today_outlined),
                onTap: () async {
                  final picked = await showDatePicker(
                    context: context,
                    initialDate: clock.now.add(const Duration(days: 30)),
                    firstDate: clock.now,
                    lastDate: clock.now.add(const Duration(days: 730)),
                  );
                  if (picked == null || !context.mounted) return;
                  final time = await showTimePicker(
                    context: context,
                    initialTime: const TimeOfDay(hour: 18, minute: 0),
                  );
                  if (time == null || !context.mounted) return;
                  setState(() {
                    eventDate = DateTime.utc(
                      picked.year,
                      picked.month,
                      picked.day,
                      time.hour,
                      time.minute,
                    );
                  });
                },
              ),
            ],
          ),
          actions: [
            TextButton(
              onPressed: () => Navigator.of(context).maybePop(false),
              child: const Text('Cancel'),
            ),
            DialogSaveButton(
              label: 'Create',
              validate: () => nameController.text.trim().isEmpty
                  ? 'Event name is required'
                  : guestCountController.text.trim().isNotEmpty &&
                          (int.tryParse(guestCountController.text.trim()) ??
                                  0) <=
                              0
                      ? 'Enter a positive guest count'
                      : eventDate != null &&
                              clock.instantOrNull(eventDate!) == null
                          ? "That time doesn't exist on this date because clocks go forward. Choose another time."
                          : null,
              save: () async {
                await container.read(crmRepositoryProvider).createBeo(
                      requestId: requestId,
                      venueId: venueId,
                      eventName: nameController.text.trim(),
                      eventDate: eventDate == null
                          ? null
                          : clock.instantOrNull(eventDate!),
                      guestCount:
                          int.tryParse(guestCountController.text.trim()),
                    );
                container.invalidate(crmBeosProvider(venueId));
              },
            ),
          ],
        ),
      ),
    );
  }
}

class _BeoTile extends ConsumerStatefulWidget {
  const _BeoTile({required this.beo, required this.venueId});

  final CrmBeo beo;
  final String venueId;

  @override
  ConsumerState<_BeoTile> createState() => _BeoTileState();
}

class _BeoTileState extends ConsumerState<_BeoTile> {
  bool converting = false;

  /// A status change is in flight; a second tap must not send another.
  bool updating = false;

  @override
  Widget build(BuildContext context) {
    final beo = widget.beo;
    final venueId = widget.venueId;
    return ExpansionTile(
      title: Text(beo.eventName),
      subtitle: Text(
        [
          beo.status,
          if (beo.eventDate != null)
            ref.watch(venueClockProvider).formatDateTime(beo.eventDate!),
          if (beo.guestCount != null) '${beo.guestCount} guests',
        ].join(' · '),
      ),
      children: [
        Padding(
          padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 8),
          child: Wrap(
            spacing: 8,
            children: [
              OutlinedButton.icon(
                onPressed: () => Navigator.of(context).push(
                  MaterialPageRoute(
                    builder: (_) => CrmBeoDetailScreen(beo: beo),
                  ),
                ),
                icon: const Icon(Icons.visibility_outlined),
                label: const Text('View BEO'),
              ),
              OutlinedButton.icon(
                onPressed: () => showEditBeoDialog(context, beo),
                icon: const Icon(Icons.edit_outlined),
                label: const Text('Edit'),
              ),
              if (beo.status != 'confirmed' && beo.status != 'cancelled')
                OutlinedButton(
                  onPressed: () async {
                    final container =
                        ProviderScope.containerOf(context, listen: false);
                    // The database rejects confirming a BEO with no start time (22023), so
                    // explain that here instead of showing a generic failure.
                    if (beo.eventDate == null) {
                      ScaffoldMessenger.of(context).showSnackBar(
                        const SnackBar(
                          content: Text(
                            'Set an event date with Edit before confirming this BEO.',
                          ),
                        ),
                      );
                      return;
                    }
                    if (updating) return;
                    setState(() => updating = true);
                    try {
                      await container
                          .read(crmRepositoryProvider)
                          .updateBeoStatus(beoId: beo.id, status: 'confirmed');
                      container.invalidate(crmBeosProvider(venueId));
                    } catch (e) {
                      if (context.mounted) {
                        ScaffoldMessenger.of(context).showSnackBar(
                          SnackBar(content: Text(_friendlyError(e))),
                        );
                      }
                    } finally {
                      if (mounted) setState(() => updating = false);
                    }
                  },
                  child: const Text('Confirm'),
                ),
              if (beo.status != 'cancelled')
                OutlinedButton(
                  onPressed: () async {
                    if (updating) return;
                    final container =
                        ProviderScope.containerOf(context, listen: false);
                    final confirmed = await showDialog<bool>(
                      context: context,
                      builder: (dialog) => AlertDialog(
                        title: const Text('Cancel this event?'),
                        content: Text(
                          'Cancel ${beo.eventName} and release its reservation? You can restore it from this list.',
                        ),
                        actions: [
                          TextButton(
                            onPressed: () => Navigator.pop(dialog, false),
                            child: const Text('Keep event'),
                          ),
                          FilledButton(
                            onPressed: () => Navigator.pop(dialog, true),
                            child: const Text('Cancel event'),
                          ),
                        ],
                      ),
                    );
                    if (confirmed != true || !context.mounted) return;
                    setState(() => updating = true);
                    try {
                      await container
                          .read(crmRepositoryProvider)
                          .updateBeoStatus(beoId: beo.id, status: 'cancelled');
                      container.invalidate(crmBeosProvider(venueId));
                    } catch (_) {
                      if (context.mounted) {
                        ScaffoldMessenger.of(context).showSnackBar(
                          const SnackBar(
                            content: Text('Could not cancel BEO.'),
                          ),
                        );
                      }
                    } finally {
                      if (mounted) setState(() => updating = false);
                    }
                  },
                  child: const Text('Cancel'),
                ),
              if (beo.status == 'cancelled')
                OutlinedButton(
                  onPressed: () async {
                    if (updating) return;
                    final container =
                        ProviderScope.containerOf(context, listen: false);
                    setState(() => updating = true);
                    try {
                      await container
                          .read(crmRepositoryProvider)
                          .updateBeoStatus(beoId: beo.id, status: 'draft');
                      container.invalidate(crmBeosProvider(venueId));
                    } catch (e) {
                      if (context.mounted) {
                        ScaffoldMessenger.of(context).showSnackBar(
                          SnackBar(content: Text(_friendlyError(e))),
                        );
                      }
                    } finally {
                      if (mounted) setState(() => updating = false);
                    }
                  },
                  child: const Text('Restore to draft'),
                ),
              // Only a confirmed BEO can become a contract; draft/sent/cancelled ones cannot.
              if (beo.status == 'confirmed')
                FilledButton(
                  onPressed: converting
                      ? null
                      : () async {
                          final container =
                              ProviderScope.containerOf(context, listen: false);
                          setState(() => converting = true);
                          try {
                            final result = await container
                                .read(crmRepositoryProvider)
                                .convertBeoToContract(beoId: beo.id);
                            container.invalidate(crmContractsProvider(venueId));
                            if (context.mounted) {
                              ScaffoldMessenger.of(context).showSnackBar(
                                SnackBar(
                                  content: Text(
                                    result.alreadyExisted
                                        ? 'A contract already exists for this BEO.'
                                        : 'Contract created.',
                                  ),
                                ),
                              );
                            }
                          } catch (e) {
                            if (context.mounted) {
                              ScaffoldMessenger.of(context).showSnackBar(
                                SnackBar(content: Text(_friendlyError(e))),
                              );
                            }
                          } finally {
                            if (mounted) setState(() => converting = false);
                          }
                        },
                  child:
                      Text(converting ? 'Converting…' : 'Convert to contract'),
                ),
            ],
          ),
        ),
      ],
    );
  }

  String _friendlyError(Object error) {
    final message = error.toString();
    if (message.contains('reservation_hold_conflict')) {
      return 'This time overlaps an existing reservation or confirmed event. Review the reservation book before confirming.';
    }
    return 'Something went wrong. Please try again.';
  }
}

class _ContractsTab extends ConsumerWidget {
  const _ContractsTab({required this.venueId});

  final String venueId;

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final contractsAsync = ref.watch(crmContractsProvider(venueId));

    return RefreshIndicator(
      onRefresh: () async => ref.refresh(crmContractsProvider(venueId).future),
      child: contractsAsync.when(
        loading: () => const Center(child: CircularProgressIndicator()),
        error: (_, __) =>
            const Center(child: Text('Could not load contracts.')),
        data: (contracts) {
          if (contracts.isEmpty) {
            return LayoutBuilder(
              builder: (context, constraints) => SingleChildScrollView(
                physics: const AlwaysScrollableScrollPhysics(),
                child: SizedBox(
                  height: constraints.maxHeight,
                  child: const Center(
                    child: Text(
                      'No contracts yet — convert a confirmed BEO to create one.',
                    ),
                  ),
                ),
              ),
            );
          }
          return ListView(
            children: [
              for (final contract in contracts)
                _ContractTile(contract: contract, venueId: venueId),
            ],
          );
        },
      ),
    );
  }
}

/// Contracts with a status change in flight, so a second selection does not send another.
final _busyContractIds = <String>{};

class _ContractTile extends ConsumerWidget {
  const _ContractTile({required this.contract, required this.venueId});

  final CrmContract contract;
  final String venueId;

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    return ListTile(
      title: Text(contract.contractNumber),
      subtitle: Text(
        [
          contract.status,
          if (contract.eventName != null) contract.eventName!,
        ].join(' · '),
      ),
      trailing: contract.status != 'cancelled'
          ? PopupMenuButton<String>(
              onSelected: (status) async {
                final container =
                    ProviderScope.containerOf(context, listen: false);
                if (status == _recordSignatureAction) {
                  await _recordSignature(context, ref);
                  return;
                }
                if (!_busyContractIds.add(contract.id)) return;
                try {
                  await container
                      .read(crmRepositoryProvider)
                      .updateContractStatus(
                        contractId: contract.id,
                        status: status,
                      );
                  container.invalidate(crmContractsProvider(venueId));
                } catch (_) {
                  if (context.mounted) {
                    ScaffoldMessenger.of(context).showSnackBar(
                      const SnackBar(
                        content: Text('Could not update contract status.'),
                      ),
                    );
                  }
                } finally {
                  _busyContractIds.remove(contract.id);
                }
              },
              itemBuilder: (context) => [
                if (contract.canRecordSignature)
                  const PopupMenuItem(
                    value: _recordSignatureAction,
                    child: Text('Record client signature…'),
                  ),
                // Signed states are reachable only through the signature action above, which
                // keeps the evidence; the database refuses them as plain status updates.
                for (final status in contract.selectableStatuses)
                  PopupMenuItem(value: status, child: Text(status)),
              ],
            )
          : null,
    );
  }

  static const _recordSignatureAction = '__record_signature';

  Future<void> _recordSignature(BuildContext context, WidgetRef ref) async {
    final container = ProviderScope.containerOf(context, listen: false);
    final result = await showDialog<_SignatureInput>(
      context: context,
      builder: (_) => const _RecordSignatureDialog(),
    );
    if (result == null || !context.mounted) return;
    try {
      await container.read(crmRepositoryProvider).recordContractSignature(
            contractId: contract.id,
            signerName: result.name,
            fullySigned: result.fullySigned,
            note: result.note,
          );
      container.invalidate(crmContractsProvider(venueId));
    } catch (_) {
      if (context.mounted) {
        ScaffoldMessenger.of(context).showSnackBar(
          const SnackBar(content: Text('Could not record the signature.')),
        );
      }
    }
  }
}

class _SignatureInput {
  const _SignatureInput({
    required this.name,
    required this.fullySigned,
    this.note,
  });

  final String name;
  final bool fullySigned;
  final String? note;
}

/// Owns its text controllers so they are disposed only after the dialog route has finished
/// animating away (disposing them right after pop trips "used after being disposed").
class _RecordSignatureDialog extends StatefulWidget {
  const _RecordSignatureDialog();

  @override
  State<_RecordSignatureDialog> createState() => _RecordSignatureDialogState();
}

class _RecordSignatureDialogState extends State<_RecordSignatureDialog> {
  final _name = TextEditingController();
  final _note = TextEditingController();
  var _fullySigned = true;
  String? _error;

  @override
  void dispose() {
    _name.dispose();
    _note.dispose();
    super.dispose();
  }

  void _submit() {
    final name = _name.text.trim();
    if (name.length < 2) {
      setState(() => _error = "Enter the signer's full name.");
      return;
    }
    final note = _note.text.trim();
    Navigator.of(context).pop(
      _SignatureInput(
        name: name,
        fullySigned: _fullySigned,
        note: note.isEmpty ? null : note,
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    return AlertDialog(
      title: const Text('Record client signature'),
      content: Column(
        mainAxisSize: MainAxisSize.min,
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          const Text(
            'Confirm the client has signed this contract. The terms are frozen '
            'and your name, the time and a fingerprint of the terms are kept as evidence.',
          ),
          const SizedBox(height: 12),
          TextField(
            controller: _name,
            autofocus: true,
            decoration: InputDecoration(
              labelText: 'Signer full name',
              errorText: _error,
            ),
          ),
          TextField(
            controller: _note,
            decoration: const InputDecoration(
              labelText: 'Note (optional, e.g. signed in person)',
            ),
          ),
          CheckboxListTile(
            contentPadding: EdgeInsets.zero,
            value: _fullySigned,
            onChanged: (value) => setState(() => _fullySigned = value ?? true),
            title: const Text('All parties have signed'),
          ),
        ],
      ),
      actions: [
        TextButton(
          onPressed: () => Navigator.of(context).pop(),
          child: const Text('Cancel'),
        ),
        FilledButton(
          onPressed: _submit,
          child: const Text('Record signature'),
        ),
      ],
    );
  }
}

class _ForecastTab extends ConsumerWidget {
  const _ForecastTab({required this.venueId});

  final String venueId;

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final forecastAsync = ref.watch(crmForecastProvider(venueId));
    final staleAsync = ref.watch(crmStaleLeadsProvider(venueId));

    return RefreshIndicator(
      onRefresh: () => Future.wait([
        ref.refresh(crmForecastProvider(venueId).future),
        ref.refresh(crmStaleLeadsProvider(venueId).future),
      ]),
      child: ListView(
        padding: const EdgeInsets.all(12),
        children: [
          Text(
            'Pipeline forecast',
            style: Theme.of(context).textTheme.titleMedium,
          ),
          const SizedBox(height: 8),
          forecastAsync.when(
            loading: () => const Center(child: CircularProgressIndicator()),
            error: (_, __) => const Text('Could not load forecast.'),
            data: (rows) => Column(
              children: [
                for (final row in rows)
                  Card(
                    child: ListTile(
                      title: Text(row.status),
                      subtitle: Text(
                        '${row.leadCount} lead${row.leadCount == 1 ? '' : 's'}',
                      ),
                      trailing: Text(
                        '\$${(row.weightedValueCents / 100).toStringAsFixed(2)}',
                      ),
                    ),
                  ),
              ],
            ),
          ),
          const SizedBox(height: 24),
          Text(
            'Stale leads (no activity in 5+ days)',
            style: Theme.of(context).textTheme.titleMedium,
          ),
          const SizedBox(height: 8),
          staleAsync.when(
            loading: () => const Center(child: CircularProgressIndicator()),
            error: (_, __) => const Text('Could not load stale leads.'),
            data: (leads) => leads.isEmpty
                ? const Text('No stale leads — nice work.')
                : Column(
                    children: [
                      for (final lead in leads)
                        ListTile(
                          title: Text(lead.fullName),
                          subtitle: Text(
                            '${lead.status} · ${lead.daysSinceActivity} days since activity',
                          ),
                        ),
                    ],
                  ),
          ),
        ],
      ),
    );
  }
}
