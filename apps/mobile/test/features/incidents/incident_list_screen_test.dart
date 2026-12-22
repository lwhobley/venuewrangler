import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:image_picker/image_picker.dart';
import 'package:supabase_flutter/supabase_flutter.dart' show PostgrestException;
import 'package:venuewrangler_mobile/core/auth/auth_providers.dart';
import 'package:venuewrangler_mobile/core/offline/offline_queue_providers.dart';
import 'package:venuewrangler_mobile/core/offline/offline_queue_store.dart';
import 'package:venuewrangler_mobile/core/offline/pending_mutation.dart';
import 'package:venuewrangler_mobile/features/incidents/application/incidents_providers.dart';
import 'package:venuewrangler_mobile/features/incidents/data/incidents_repository.dart';
import 'package:venuewrangler_mobile/features/incidents/domain/incident.dart';
import 'package:venuewrangler_mobile/features/incidents/presentation/incident_list_screen.dart';
import 'package:venuewrangler_mobile/features/media/application/image_picker_service.dart';
import 'package:venuewrangler_mobile/features/media/application/media_providers.dart';
import 'package:venuewrangler_mobile/features/media/application/photo_annotator.dart';
import 'package:venuewrangler_mobile/features/media/data/media_repository.dart';
import 'package:venuewrangler_mobile/features/venues/application/venues_providers.dart';
import 'package:venuewrangler_mobile/features/venues/domain/venue.dart';

class _InMemoryOfflineQueueStore implements OfflineQueueStore {
  List<PendingMutation> saved = const [];

  @override
  Future<List<PendingMutation>> loadAll() async => saved;

  @override
  Future<void> saveAll(List<PendingMutation> mutations) async {
    saved = mutations;
  }
}

class _FakeIncidentsRepository implements IncidentsRepository {
  _FakeIncidentsRepository(this.incidents);

  List<Incident> incidents;
  bool simulateOffline = false;
  String? lastReportedTitle;
  String? lastResolvedId;
  Object? evidenceError;
  List<String> evidenceUrls = const [];

  @override
  Future<List<String>> fetchEvidenceUrls(String incidentId) async {
    if (evidenceError != null) throw evidenceError!;
    return evidenceUrls;
  }

  @override
  Future<List<Incident>> fetchIncidentsForVenue(String venueId) async =>
      incidents;

  @override
  Future<void> reportIncident({
    required String incidentId,
    required String venueId,
    required String title,
    String? description,
    required IncidentSeverity severity,
  }) async {
    if (simulateOffline) {
      throw const SocketException('network unreachable');
    }
    lastReportedTitle = title;
  }

  Object? resolveError;

  @override
  Future<void> updateStatus(String incidentId, IncidentStatus status) async {
    if (resolveError != null) throw resolveError!;
    lastResolvedId = incidentId;
  }
}

class _FakeImagePickerService implements ImagePickerService {
  _FakeImagePickerService(this.pathToReturn);

  final String? pathToReturn;

  @override
  Future<String?> pickImage({required ImageSource source}) async =>
      pathToReturn;
}

class _FakeMediaRepository implements MediaRepository {
  String? lastIncidentId;
  String? lastObjectPath;

  /// Thrown by the upload while set.
  Object? error;

  @override
  Future<void> uploadIncidentEvidence({
    required String attachmentId,
    required String incidentId,
    required String objectPath,
    required String localFilePath,
  }) async {
    if (error != null) throw error!;
    lastIncidentId = incidentId;
    lastObjectPath = objectPath;
  }
}

void main() {
  final venue = Venue(
    id: 'venue-1',
    organizationId: 'org-1',
    name: 'Venue One',
    createdAt: DateTime(2026),
  );

  final openIncident = Incident(
    id: 'incident-1',
    venueId: 'venue-1',
    organizationId: 'org-1',
    title: 'Spilled drink at bar',
    severity: IncidentSeverity.low,
    status: IncidentStatus.open,
    createdAt: DateTime(2026),
  );

  List<Override> baseOverrides(_FakeIncidentsRepository fakeRepo) => [
        activeVenueProvider.overrideWith((ref) => venue),
        currentUserIdProvider.overrideWithValue('user-1'),
        incidentsRepositoryProvider.overrideWithValue(fakeRepo),
        offlineQueueStoreProvider
            .overrideWithValue(_InMemoryOfflineQueueStore()),
      ];

  testWidgets('shows an empty state when there are no incidents',
      (tester) async {
    await tester.pumpWidget(
      ProviderScope(
        overrides: baseOverrides(_FakeIncidentsRepository(const [])),
        child: const MaterialApp(home: IncidentListScreen()),
      ),
    );
    await tester.pumpAndSettle();

    expect(find.text('No incidents reported.'), findsOneWidget);
  });

  testWidgets('lists incidents and resolving one calls the repository',
      (tester) async {
    final fakeRepo = _FakeIncidentsRepository([openIncident]);

    await tester.pumpWidget(
      ProviderScope(
        overrides: baseOverrides(fakeRepo),
        child: const MaterialApp(home: IncidentListScreen()),
      ),
    );
    await tester.pumpAndSettle();

    expect(find.text('Spilled drink at bar'), findsOneWidget);

    await tester.tap(find.widgetWithText(TextButton, 'Resolve'));
    await tester.pumpAndSettle();

    expect(fakeRepo.lastResolvedId, 'incident-1');
  });

  testWidgets('a network failure while resolving is reported, not swallowed',
      (tester) async {
    final fakeRepo = _FakeIncidentsRepository([openIncident])
      ..resolveError = const SocketException('network unreachable');

    await tester.pumpWidget(
      ProviderScope(
        overrides: baseOverrides(fakeRepo),
        child: const MaterialApp(home: IncidentListScreen()),
      ),
    );
    await tester.pumpAndSettle();

    await tester.tap(find.widgetWithText(TextButton, 'Resolve'));
    await tester.pumpAndSettle();

    expect(
      find.text('Something went wrong. Please try again.'),
      findsOneWidget,
    );
  });

  testWidgets(
      'reports and photos that could not be synced are shown with the reason '
      'and can be dismissed', (tester) async {
    final store = _InMemoryOfflineQueueStore()
      ..saved = [
        buildIncidentReportMutation(
          incidentId: 'draft-1',
          venueId: 'venue-1',
          title: 'Broken glass',
          severity: IncidentSeverity.low,
          userId: 'user-1',
        ).withConflict('You no longer have permission to report incidents.'),
        buildIncidentEvidenceUploadMutation(
          attachmentId: 'attachment-1',
          incidentId: 'incident-1',
          objectPath: 'org-1/venue-1/incident-1/attachment-1.jpg',
          localFilePath: '/tmp/evidence.jpg',
          userId: 'user-1',
        ).withConflict('The photo could not be prepared for upload.'),
        // Someone else's on the same device: never shown to this user.
        buildIncidentReportMutation(
          incidentId: 'draft-2',
          venueId: 'venue-1',
          title: 'Not mine',
          severity: IncidentSeverity.low,
          userId: 'user-2',
        ).withConflict('This change reached the retry limit.'),
      ];

    await tester.pumpWidget(
      ProviderScope(
        overrides: [
          activeVenueProvider.overrideWith((ref) => venue),
          currentUserIdProvider.overrideWithValue('user-1'),
          incidentsRepositoryProvider
              .overrideWithValue(_FakeIncidentsRepository([openIncident])),
          offlineQueueStoreProvider.overrideWithValue(store),
        ],
        child: const MaterialApp(home: IncidentListScreen()),
      ),
    );
    await tester.pumpAndSettle();

    expect(find.byType(MaterialBanner), findsNWidgets(2));
    expect(
      find.text(
        'Your incident report "Broken glass" was not saved. '
        'You no longer have permission to report incidents.',
      ),
      findsOneWidget,
    );
    expect(
      find.textContaining('The photo could not be prepared for upload.'),
      findsOneWidget,
    );
    expect(find.textContaining('Not mine'), findsNothing);
    expect(find.text('Spilled drink at bar'), findsOneWidget);

    await tester.tap(find.text('Dismiss').first);
    await tester.pumpAndSettle();

    expect(find.byType(MaterialBanner), findsOneWidget);
    expect(store.saved.map((m) => m.id), ['attachment-1', 'draft-2']);
  });

  testWidgets('reporting an incident online calls the repository',
      (tester) async {
    final fakeRepo = _FakeIncidentsRepository([]);

    await tester.pumpWidget(
      ProviderScope(
        overrides: baseOverrides(fakeRepo),
        child: const MaterialApp(home: IncidentListScreen()),
      ),
    );
    await tester.pumpAndSettle();

    await tester
        .tap(find.widgetWithText(FloatingActionButton, 'Report incident'));
    await tester.pumpAndSettle();

    await tester.enterText(
      find.widgetWithText(TextField, 'What happened?'),
      'Broken glass',
    );
    await tester.tap(find.widgetWithText(FilledButton, 'Report'));
    await tester.pumpAndSettle();

    expect(fakeRepo.lastReportedTitle, 'Broken glass');
  });

  testWidgets(
      'reporting while offline queues the mutation and shows a syncing draft',
      (tester) async {
    final fakeRepo = _FakeIncidentsRepository([])..simulateOffline = true;

    await tester.pumpWidget(
      ProviderScope(
        overrides: baseOverrides(fakeRepo),
        child: const MaterialApp(home: IncidentListScreen()),
      ),
    );
    await tester.pumpAndSettle();

    await tester
        .tap(find.widgetWithText(FloatingActionButton, 'Report incident'));
    await tester.pumpAndSettle();

    await tester.enterText(
      find.widgetWithText(TextField, 'What happened?'),
      'Broken glass',
    );
    await tester.tap(find.widgetWithText(FilledButton, 'Report'));
    await tester.pumpAndSettle();

    expect(fakeRepo.lastReportedTitle, isNull);
    expect(find.textContaining('Saved offline'), findsOneWidget);
    expect(find.text('Broken glass'), findsOneWidget);
    expect(find.text('Syncing…'), findsOneWidget);
  });

  testWidgets(
      'attaching a photo and reporting online uploads the evidence afterward',
      (tester) async {
    final fakeIncidents = _FakeIncidentsRepository([]);
    final fakeMedia = _FakeMediaRepository();

    await tester.pumpWidget(
      ProviderScope(
        overrides: [
          ...baseOverrides(fakeIncidents),
          imagePickerServiceProvider
              .overrideWithValue(_FakeImagePickerService('/tmp/evidence.jpg')),
          mediaRepositoryProvider.overrideWithValue(fakeMedia),
          photoAnnotatorProvider
              .overrideWithValue((context, path) async => path),
        ],
        child: const MaterialApp(home: IncidentListScreen()),
      ),
    );
    await tester.pumpAndSettle();

    await tester
        .tap(find.widgetWithText(FloatingActionButton, 'Report incident'));
    await tester.pumpAndSettle();

    await tester.enterText(
      find.widgetWithText(TextField, 'What happened?'),
      'Broken glass',
    );
    await tester.tap(find.widgetWithText(TextButton, 'Attach photo'));
    await tester.pumpAndSettle();
    expect(find.text('Photo attached'), findsOneWidget);

    await tester.tap(find.widgetWithText(FilledButton, 'Report'));
    await tester.pumpAndSettle();

    expect(fakeIncidents.lastReportedTitle, 'Broken glass');
    expect(fakeMedia.lastIncidentId, isNotNull);
    expect(
      fakeMedia.lastObjectPath,
      matches(RegExp(r'^org-1/venue-1/[^/]+/[^/]+\.')),
    );
  });

  group('attaching a photo to an existing incident', () {
    Future<_FakeMediaRepository> attach(
      WidgetTester tester, {
      Object? error,
      _InMemoryOfflineQueueStore? store,
    }) async {
      final media = _FakeMediaRepository()..error = error;
      await tester.pumpWidget(
        ProviderScope(
          overrides: [
            activeVenueProvider.overrideWith((ref) => venue),
            currentUserIdProvider.overrideWithValue('user-1'),
            incidentsRepositoryProvider
                .overrideWithValue(_FakeIncidentsRepository([openIncident])),
            offlineQueueStoreProvider
                .overrideWithValue(store ?? _InMemoryOfflineQueueStore()),
            imagePickerServiceProvider.overrideWithValue(
              _FakeImagePickerService('/tmp/evidence.jpg'),
            ),
            mediaRepositoryProvider.overrideWithValue(media),
            photoAnnotatorProvider
                .overrideWithValue((context, path) async => path),
          ],
          child: const MaterialApp(home: IncidentListScreen()),
        ),
      );
      await tester.pumpAndSettle();
      await tester.tap(find.text('Spilled drink at bar'));
      await tester.pumpAndSettle();
      await tester.tap(find.text('Attach photo'));
      await tester.pumpAndSettle();
      return media;
    }

    testWidgets('uploads it to that incident', (tester) async {
      final media = await attach(tester);
      expect(media.lastIncidentId, 'incident-1');
      expect(
        media.lastObjectPath,
        matches(RegExp(r'^org-1/venue-1/incident-1/[^/]+\.jpg$')),
      );
      expect(find.text('Photo attached.'), findsOneWidget);
    });

    testWidgets('a refusal is reported', (tester) async {
      await attach(
        tester,
        error: const PostgrestException(message: 'denied', code: '42501'),
      );
      expect(
        find.text("You don't have permission to attach evidence to this "
            'incident.'),
        findsOneWidget,
      );
    });

    testWidgets('offline it is queued', (tester) async {
      final store = _InMemoryOfflineQueueStore();
      await attach(
        tester,
        error: const SocketException('network unreachable'),
        store: store,
      );
      expect(
        find.text("The photo will upload once you're back online."),
        findsOneWidget,
      );
      expect(store.saved.single.kind, kIncidentEvidenceUploadMutationKind);
      expect(store.saved.single.payload['incidentId'], 'incident-1');
    });
  });

  testWidgets('a failure loading evidence is reported, not shown as none',
      (tester) async {
    final fakeRepo = _FakeIncidentsRepository([openIncident])
      ..evidenceError = StateError('signing failed');
    await tester.pumpWidget(
      ProviderScope(
        overrides: baseOverrides(fakeRepo),
        child: const MaterialApp(home: IncidentListScreen()),
      ),
    );
    await tester.pumpAndSettle();

    await tester.tap(find.text('Spilled drink at bar'));
    await tester.pumpAndSettle();

    expect(find.text('Evidence could not be loaded.'), findsOneWidget);
    expect(find.text('No evidence attached.'), findsNothing);
  });

  testWidgets('an incident without photos says there is no evidence',
      (tester) async {
    final fakeRepo = _FakeIncidentsRepository([openIncident]);
    await tester.pumpWidget(
      ProviderScope(
        overrides: baseOverrides(fakeRepo),
        child: const MaterialApp(home: IncidentListScreen()),
      ),
    );
    await tester.pumpAndSettle();

    await tester.tap(find.text('Spilled drink at bar'));
    await tester.pumpAndSettle();

    expect(find.text('No evidence attached.'), findsOneWidget);
  });
}
