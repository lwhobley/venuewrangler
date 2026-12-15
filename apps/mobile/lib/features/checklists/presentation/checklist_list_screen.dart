import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:go_router/go_router.dart';

import '../../../core/offline/offline_queue_providers.dart';
import '../../../core/widgets/offline_conflict_banner.dart';
import '../../venues/application/venues_providers.dart';
import '../application/checklists_providers.dart';
import '../domain/checklist_template.dart';

class ChecklistListScreen extends ConsumerWidget {
  const ChecklistListScreen({super.key});

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final venue = ref.watch(activeVenueProvider);
    if (venue == null) {
      return const Scaffold(body: Center(child: Text('No venue selected.')));
    }

    final templatesAsync =
        ref.watch(checklistTemplatesForVenueProvider(venue.id));
    // Only this user's queued work: the queue is shared across accounts on a device.
    final conflicts = ref
        .watch(userOfflineQueueProvider)
        .conflicts
        .where((m) => m.kind == kChecklistCompletionSubmitMutationKind)
        .toList(growable: false);
    final titlesById = {
      for (final template
          in templatesAsync.valueOrNull ?? const <ChecklistTemplate>[])
        template.id: template.title,
    };

    return Scaffold(
      appBar: AppBar(
        title: const Text('Checklists'),
      ),
      body: Column(
        children: [
          for (final conflict in conflicts)
            OfflineConflictBanner(
              summary: switch (titlesById[conflict.payload['templateId']]) {
                final title? =>
                  'Your offline submission of "$title" was not saved.',
                null => 'A checklist you submitted offline was not saved.',
              },
              mutation: conflict,
              onDismiss: () => ref
                  .read(offlineQueueControllerProvider.notifier)
                  .dismissConflict(conflict.id),
            ),
          Expanded(
            child: templatesAsync.when(
              loading: () => const Center(child: CircularProgressIndicator()),
              error: (error, _) => Center(
                child: Column(
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    const Text('Could not load checklists.'),
                    const SizedBox(height: 12),
                    OutlinedButton(
                      onPressed: () => ref.invalidate(
                        checklistTemplatesForVenueProvider(venue.id),
                      ),
                      child: const Text('Retry'),
                    ),
                  ],
                ),
              ),
              data: (templates) {
                if (templates.isEmpty) {
                  return const Center(
                    child: Text('No checklists set up for this venue yet.'),
                  );
                }
                return ListView.builder(
                  itemCount: templates.length,
                  itemBuilder: (context, index) {
                    final template = templates[index];
                    return ListTile(
                      leading: const Icon(Icons.checklist_outlined),
                      title: Text(template.title),
                      subtitle: template.perPerson
                          ? const Text('Everyone ticks this for themselves')
                          : null,
                      trailing: const Icon(Icons.chevron_right),
                      onTap: () => context.push(
                        '/checklists/${template.id}',
                        extra: template,
                      ),
                    );
                  },
                );
              },
            ),
          ),
        ],
      ),
    );
  }
}
