import '../../../core/widgets/dialog_save_button.dart';
import 'dart:async';

import 'package:flutter/foundation.dart' show kIsWeb;
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:image_picker/image_picker.dart';
import 'package:supabase_flutter/supabase_flutter.dart';
import 'package:uuid/uuid.dart';

import '../../../core/auth/auth_providers.dart';
import '../../../core/errors/transport_failure.dart';
import '../../../core/offline/offline_queue_controller.dart';
import '../../../core/offline/offline_queue_providers.dart';
import '../../../core/widgets/offline_conflict_banner.dart';
import '../../../core/widgets/show_dialog_disposing.dart';
import '../../media/application/image_picker_service.dart';
import '../../media/application/media_providers.dart';
import '../../media/application/photo_annotator.dart';
import '../../venues/application/venues_providers.dart';
import '../../venues/domain/venue.dart';
import '../application/incidents_providers.dart';
import '../domain/incident.dart';
import '../../../core/privacy/screen_security.dart';

const _uuid = Uuid();

/// Incident reports are offline-writable ("incident drafts" in the migration plan): see
/// `_reportIncident` below for the try-online-then-queue fallback, the same pattern used by
/// features/checklists for completion submission. An optional evidence photo is handled the
/// same way via features/media (the "media-upload-retry metadata" item in the plan's offline
/// scope) — see `_attachPhotoIfPicked`, which runs only after the incident report itself has
/// either succeeded or been queued, since an attachment row can't exist before its incident
/// does (see the ordering note in media_providers.dart).
class IncidentListScreen extends ConsumerWidget {
  const IncidentListScreen({super.key});

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final venue = ref.watch(activeVenueProvider);
    if (venue == null) {
      return const Scaffold(body: Center(child: Text('No venue selected.')));
    }

    final incidentsAsync = ref.watch(incidentsForVenueProvider(venue.id));
    final queueState = ref.watch(offlineQueueControllerProvider);
    final currentUserId = ref.watch(currentUserIdProvider);
    final draftTitlesById = {
      for (final mutation in queueState.pending)
        if (mutation.kind == kIncidentReportMutationKind &&
            mutation.userId == currentUserId &&
            mutation.payload['venueId'] == venue.id)
          mutation.payload['incidentId'] as String:
              mutation.payload['title'] as String,
    };
    // Reports and evidence photos that could not be synced; not limited to this venue, so
    // one made at another venue is not hidden for good.
    final conflicts = queueState.conflicts
        .where(
          (mutation) =>
              mutation.userId == currentUserId &&
              (mutation.kind == kIncidentReportMutationKind ||
                  mutation.kind == kIncidentEvidenceUploadMutationKind),
        )
        .toList(growable: false);

    return SecureScreen(
      child: Scaffold(
        appBar: AppBar(
          title: const Text('Incidents'),
        ),
        body: Column(
          children: [
            for (final conflict in conflicts)
              OfflineConflictBanner(
                summary: conflict.kind == kIncidentReportMutationKind
                    ? 'Your incident report "${conflict.payload['title']}" was '
                        'not saved.'
                    : 'An evidence photo you attached offline was not uploaded.',
                mutation: conflict,
                onDismiss: () => ref
                    .read(offlineQueueControllerProvider.notifier)
                    .dismissConflict(conflict.id),
              ),
            Expanded(
              child: RefreshIndicator(
                onRefresh: () async =>
                    ref.refresh(incidentsForVenueProvider(venue.id).future),
                child: incidentsAsync.when(
                  loading: () =>
                      const Center(child: CircularProgressIndicator()),
                  error: (error, _) => Center(
                    child: Column(
                      mainAxisSize: MainAxisSize.min,
                      children: [
                        const Text('Could not load incidents.'),
                        const SizedBox(height: 12),
                        OutlinedButton(
                          onPressed: () => ref
                              .invalidate(incidentsForVenueProvider(venue.id)),
                          child: const Text('Retry'),
                        ),
                      ],
                    ),
                  ),
                  data: (incidents) {
                    final hasDrafts = draftTitlesById.isNotEmpty;
                    if (incidents.isEmpty && !hasDrafts) {
                      return LayoutBuilder(
                        builder: (context, constraints) =>
                            SingleChildScrollView(
                          physics: const AlwaysScrollableScrollPhysics(),
                          child: SizedBox(
                            height: constraints.maxHeight,
                            child: const Center(
                              child: Text('No incidents reported.'),
                            ),
                          ),
                        ),
                      );
                    }
                    return ListView(
                      children: [
                        for (final title in draftTitlesById.values)
                          _DraftTile(title: title),
                        for (final incident in incidents)
                          _IncidentTile(incident: incident, venue: venue),
                      ],
                    );
                  },
                ),
              ),
            ),
          ],
        ),
        floatingActionButton: FloatingActionButton.extended(
          onPressed: () => _showReportDialog(context, ref, venue),
          icon: const Icon(Icons.report_outlined),
          label: const Text('Report incident'),
        ),
      ),
    );
  }

  Future<void> _showReportDialog(
    BuildContext context,
    WidgetRef ref,
    Venue venue,
  ) async {
    // Captured while mounted: the dialog's handlers run later, when this screen may be gone,
    // and `ref` must not be used after its widget is disposed.
    final container = ProviderScope.containerOf(context, listen: false);
    final titleController = TextEditingController();
    final descriptionController = TextEditingController();
    var severity = IncidentSeverity.medium;
    String? photoPath;

    await showDialogDisposing<bool>(
      context: context,
      disposables: [titleController, descriptionController],
      builder: (context) => StatefulBuilder(
        builder: (context, setState) => AlertDialog(
          title: const Text('Report an incident'),
          content: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              TextField(
                controller: titleController,
                autofocus: true,
                decoration: const InputDecoration(labelText: 'What happened?'),
              ),
              const SizedBox(height: 12),
              TextField(
                controller: descriptionController,
                decoration:
                    const InputDecoration(labelText: 'Details (optional)'),
                maxLines: 3,
              ),
              const SizedBox(height: 12),
              DropdownButtonFormField<IncidentSeverity>(
                initialValue: severity,
                decoration: const InputDecoration(labelText: 'Severity'),
                items: [
                  for (final value in IncidentSeverity.values)
                    DropdownMenuItem(value: value, child: Text(value.name)),
                ],
                onChanged: (value) =>
                    setState(() => severity = value ?? severity),
              ),
              // Photo evidence is captured, annotated and uploaded by file path, which a browser
              // doesn't have (dart:io File/FileImage throw on web), so the option is native-only.
              if (!kIsWeb) const SizedBox(height: 12),
              if (!kIsWeb)
                Align(
                  alignment: Alignment.centerLeft,
                  child: TextButton.icon(
                    onPressed: () async {
                      final photo = await _takePhoto(context, container);
                      if (photo == null || !context.mounted) return;
                      setState(() => photoPath = photo);
                    },
                    icon: const Icon(Icons.camera_alt_outlined),
                    label: Text(
                      photoPath == null ? 'Attach photo' : 'Photo attached',
                    ),
                  ),
                ),
            ],
          ),
          actions: [
            TextButton(
              onPressed: () => Navigator.of(context).pop(false),
              child: const Text('Cancel'),
            ),
            DialogSaveButton(
              label: 'Report',
              validate: () => titleController.text.trim().isEmpty
                  ? 'What happened? is required'
                  : null,
              save: () async {
                final saved = await _reportIncident(
                  context,
                  container,
                  venue: venue,
                  title: titleController.text.trim(),
                  description: descriptionController.text.trim().isEmpty
                      ? null
                      : descriptionController.text.trim(),
                  severity: severity,
                  photoPath: photoPath,
                );
                if (!saved) throw StateError('Incident was not saved');
              },
            ),
          ],
        ),
      ),
    );
  }

  Future<bool> _reportIncident(
    BuildContext context,
    ProviderContainer container, {
    required Venue venue,
    required String title,
    String? description,
    required IncidentSeverity severity,
    String? photoPath,
  }) async {
    final messenger = ScaffoldMessenger.of(context);
    final incidentId = _uuid.v4();

    try {
      await container.read(incidentsRepositoryProvider).reportIncident(
            incidentId: incidentId,
            venueId: venue.id,
            title: title,
            description: description,
            severity: severity,
          );
      container.invalidate(incidentsForVenueProvider(venue.id));
    } catch (error) {
      if (error is PostgrestException && error.code == '42501') {
        messenger.showSnackBar(
          const SnackBar(
            content:
                Text("You don't have permission to report incidents here."),
          ),
        );
        return false; // the incident was never created; there is nothing to attach a photo to.
      }
      if (!isTransportFailure(error)) {
        // A deterministic rejection would never succeed on retry, so do not queue it.
        messenger.showSnackBar(
          const SnackBar(
            content: Text("Couldn't report the incident. Please try again."),
          ),
        );
        return false;
      }
      await _queueIncidentOffline(
        messenger,
        container,
        incidentId,
        venue,
        title,
        description,
        severity,
      );
      if (photoPath != null) {
        await _attachPhotoOffline(
          container,
          incidentId: incidentId,
          venue: venue,
          photoPath: photoPath,
        );
      }
      return true;
    }

    if (photoPath != null) {
      await _attachPhoto(
        messenger,
        container,
        incidentId: incidentId,
        venue: venue,
        photoPath: photoPath,
      );
    }
    return true;
  }

  Future<void> _queueIncidentOffline(
    ScaffoldMessengerState messenger,
    ProviderContainer container,
    String incidentId,
    Venue venue,
    String title,
    String? description,
    IncidentSeverity severity,
  ) async {
    final mutation = buildIncidentReportMutation(
      incidentId: incidentId,
      venueId: venue.id,
      title: title,
      description: description,
      severity: severity,
    );
    final saved = await container
        .read(offlineQueueControllerProvider.notifier)
        .enqueue(mutation);

    messenger.showSnackBar(
      SnackBar(content: Text(queuedOfflineMessage(saved: saved))),
    );
  }
}

/// Takes a photo and lets the reporter mark it up (circle the damage, add a label…) before it is
/// attached; backing out of that keeps the original. Null when no photo was taken.
Future<String?> _takePhoto(
  BuildContext context,
  ProviderContainer container,
) async {
  final picked = await container
      .read(imagePickerServiceProvider)
      .pickImage(source: ImageSource.camera);
  if (picked == null || !context.mounted) return null;
  final annotated =
      await container.read(photoAnnotatorProvider)(context, picked);
  return annotated ?? picked;
}

/// Uploads [photoPath] as evidence, or queues it when offline. [justReported] picks the wording:
/// the photo goes with a report being filed now, or is added to an existing one.
Future<void> _attachPhoto(
  ScaffoldMessengerState messenger,
  ProviderContainer container, {
  required String incidentId,
  required Venue venue,
  required String photoPath,
  bool justReported = true,
}) async {
  final attachmentId = _uuid.v4();
  final extension = photoPath.contains('.') ? photoPath.split('.').last : 'jpg';
  // Path: {org}/{venue}/{incident_id}/{attachmentId}.ext — Storage RLS joins the
  // incident id (see 20261123155616_incident_evidence_rls_alignment.sql).
  final objectPath =
      '${venue.organizationId}/${venue.id}/$incidentId/$attachmentId.$extension';

  try {
    await container.read(mediaRepositoryProvider).uploadIncidentEvidence(
          attachmentId: attachmentId,
          incidentId: incidentId,
          objectPath: objectPath,
          localFilePath: photoPath,
        );
    if (!justReported) {
      messenger.showSnackBar(const SnackBar(content: Text('Photo attached.')));
    }
  } catch (error) {
    if (error is PostgrestException && error.code == '42501') {
      messenger.showSnackBar(
        SnackBar(
          content: Text(
            justReported
                ? "Incident reported, but you don't have permission to attach evidence to it."
                : "You don't have permission to attach evidence to this incident.",
          ),
        ),
      );
      return;
    }
    if (!isTransportFailure(error)) {
      messenger.showSnackBar(
        SnackBar(
          content: Text(
            justReported
                ? 'Incident reported, but the photo could not be attached. Open the incident to try again.'
                : 'The photo could not be attached. Please try again.',
          ),
        ),
      );
      return;
    }
    final saved = await _attachPhotoOffline(
      container,
      incidentId: incidentId,
      venue: venue,
      photoPath: photoPath,
      attachmentId: attachmentId,
      objectPath: objectPath,
    );
    messenger.showSnackBar(
      SnackBar(
        content: Text(
          [
            if (justReported) 'Incident reported.',
            if (saved)
              "The photo will upload once you're back online."
            else
              "The photo isn't saved for sending yet. Keep the app open until you're back online.",
          ].join(' '),
        ),
      ),
    );
  }
}

/// Returns whether the upload is stored on this device (see [OfflineQueueController.enqueue]).
Future<bool> _attachPhotoOffline(
  ProviderContainer container, {
  required String incidentId,
  required Venue venue,
  required String photoPath,
  String? attachmentId,
  String? objectPath,
}) async {
  final resolvedAttachmentId = attachmentId ?? _uuid.v4();
  final extension = photoPath.contains('.') ? photoPath.split('.').last : 'jpg';
  final resolvedObjectPath = objectPath ??
      '${venue.organizationId}/${venue.id}/$incidentId/$resolvedAttachmentId.$extension';

  final mutation = buildIncidentEvidenceUploadMutation(
    attachmentId: resolvedAttachmentId,
    incidentId: incidentId,
    objectPath: resolvedObjectPath,
    localFilePath: photoPath,
  );
  return container
      .read(offlineQueueControllerProvider.notifier)
      .enqueue(mutation);
}

class _DraftTile extends StatelessWidget {
  const _DraftTile({required this.title});

  final String title;

  @override
  Widget build(BuildContext context) {
    return ListTile(
      leading: const Icon(Icons.sync, size: 20),
      title: Text(title),
      subtitle:
          const Text('Syncing…', style: TextStyle(fontStyle: FontStyle.italic)),
    );
  }
}

class _IncidentTile extends ConsumerWidget {
  const _IncidentTile({required this.incident, required this.venue});

  final Incident incident;
  final Venue venue;

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    return ListTile(
      leading: Icon(_iconForSeverity(incident.severity)),
      title: Text(incident.title),
      subtitle: Text('${incident.severity.name} · ${incident.status.name}'),
      onTap: () => _showDetails(context, ref),
      trailing: incident.isOpen
          ? TextButton(
              onPressed: () => _resolve(context, ref),
              child: const Text('Resolve'),
            )
          : null,
    );
  }

  Future<void> _showDetails(BuildContext context, WidgetRef ref) async {
    final container = ProviderScope.containerOf(context, listen: false);
    final messenger = ScaffoldMessenger.of(context);
    final evidenceFuture =
        ref.read(incidentsRepositoryProvider).fetchEvidenceUrls(incident.id);
    // The dialog's FutureBuilder reports a failure; this only stops a failure that lands before
    // the dialog's first build from also surfacing as an unhandled error.
    unawaited(evidenceFuture.then((_) {}, onError: (_) {}));
    final attach = await showDialog<bool>(
      context: context,
      builder: (dialogContext) => AlertDialog(
        title: Text(incident.title),
        content: SizedBox(
          width: 420,
          child: SingleChildScrollView(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              mainAxisSize: MainAxisSize.min,
              children: [
                Text('${incident.severity.name} · ${incident.status.name}'),
                if ((incident.description ?? '').trim().isNotEmpty) ...[
                  const SizedBox(height: 12),
                  Text(incident.description!),
                ],
                const SizedBox(height: 16),
                FutureBuilder<List<String>>(
                  future: evidenceFuture,
                  builder: (context, snapshot) {
                    if (snapshot.hasError) {
                      return const Text('Evidence could not be loaded.');
                    }
                    if (!snapshot.hasData) {
                      return const Center(child: CircularProgressIndicator());
                    }
                    if (snapshot.data!.isEmpty) {
                      return const Text('No evidence attached.');
                    }
                    return Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        const Text('Evidence'),
                        const SizedBox(height: 8),
                        for (final url in snapshot.data!)
                          Padding(
                            padding: const EdgeInsets.only(bottom: 8),
                            child: Image.network(
                              url,
                              errorBuilder: (_, __, ___) => const Text(
                                'This evidence image is unavailable.',
                              ),
                            ),
                          ),
                      ],
                    );
                  },
                ),
              ],
            ),
          ),
        ),
        actions: [
          // Everyone the server shows an incident to (its reporter, supervisors and managers)
          // may add evidence to it. Native-only, as in the report form.
          if (!kIsWeb)
            TextButton.icon(
              onPressed: () => Navigator.of(dialogContext).pop(true),
              icon: const Icon(Icons.camera_alt_outlined),
              label: const Text('Attach photo'),
            ),
          TextButton(
            onPressed: () => Navigator.of(dialogContext).pop(),
            child: const Text('Close'),
          ),
        ],
      ),
    );
    if (attach != true || !context.mounted) return;
    final String? photo;
    try {
      photo = await _takePhoto(context, container);
    } catch (_) {
      // Such as no camera permission.
      messenger.showSnackBar(
        const SnackBar(
          content: Text('Could not take a photo. Check camera access.'),
        ),
      );
      return;
    }
    if (photo == null) return;
    await _attachPhoto(
      messenger,
      container,
      incidentId: incident.id,
      venue: venue,
      photoPath: photo,
      justReported: false,
    );
  }

  Future<void> _resolve(BuildContext context, WidgetRef ref) async {
    final container = ProviderScope.containerOf(context, listen: false);
    try {
      await ref
          .read(incidentsRepositoryProvider)
          .updateStatus(incident.id, IncidentStatus.resolved);
      container.invalidate(incidentsForVenueProvider(venue.id));
    } catch (error) {
      // Any failure (permission, constraint, or network) must surface, or the button would
      // seem to do nothing.
      if (!context.mounted) return;
      final message = error is PostgrestException && error.code == '42501'
          ? "You don't have permission to resolve this incident."
          : 'Something went wrong. Please try again.';
      ScaffoldMessenger.of(context)
          .showSnackBar(SnackBar(content: Text(message)));
    }
  }

  IconData _iconForSeverity(IncidentSeverity severity) => switch (severity) {
        IncidentSeverity.low => Icons.info_outline,
        IncidentSeverity.medium => Icons.warning_amber_outlined,
        IncidentSeverity.high => Icons.error_outline,
        IncidentSeverity.critical => Icons.dangerous_outlined,
      };
}
