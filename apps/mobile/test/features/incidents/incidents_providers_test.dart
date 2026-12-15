import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:venuewrangler_mobile/core/offline/pending_mutation.dart';
import 'package:venuewrangler_mobile/features/incidents/application/incidents_providers.dart';
import 'package:venuewrangler_mobile/features/incidents/data/incidents_repository.dart';
import 'package:venuewrangler_mobile/features/incidents/domain/incident.dart';

class _Repo implements IncidentsRepository {
  int fetches = 0;

  @override
  Future<List<Incident>> fetchIncidentsForVenue(String venueId) async {
    fetches++;
    return const [];
  }

  @override
  Future<void> reportIncident({
    required String incidentId,
    required String venueId,
    required String title,
    String? description,
    required IncidentSeverity severity,
  }) async {}

  @override
  dynamic noSuchMethod(Invocation invocation) => throw UnimplementedError();
}

void main() {
  test('an applied queued report refetches the incident list', () async {
    final repo = _Repo();
    final container = ProviderContainer(
      overrides: [incidentsRepositoryProvider.overrideWithValue(repo)],
    );
    addTearDown(container.dispose);
    // A screen is showing the list.
    container.listen(incidentsForVenueProvider('venue-1'), (_, __) {});
    await container.read(incidentsForVenueProvider('venue-1').future);

    final handler = container
        .read(incidentMutationHandlersProvider)[kIncidentReportMutationKind]!;
    final result = await handler(
      buildIncidentReportMutation(
        incidentId: 'incident-1',
        venueId: 'venue-1',
        title: 'Broken glass',
        severity: IncidentSeverity.low,
      ).payload,
    );
    await container.read(incidentsForVenueProvider('venue-1').future);

    expect(result.outcome, MutationOutcome.applied);
    expect(repo.fetches, 2);
  });
}
