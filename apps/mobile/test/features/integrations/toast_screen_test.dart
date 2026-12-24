import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:venuewrangler_mobile/features/integrations/application/toast_providers.dart';
import 'package:venuewrangler_mobile/features/integrations/data/toast_repository.dart';
import 'package:venuewrangler_mobile/features/integrations/domain/toast_models.dart';
import 'package:venuewrangler_mobile/features/integrations/presentation/toast_screen.dart';
import 'package:venuewrangler_mobile/features/venues/application/venues_providers.dart';
import 'package:venuewrangler_mobile/features/venues/domain/venue.dart';
import 'package:venuewrangler_mobile/features/workforce/application/workforce_providers.dart';
import 'package:venuewrangler_mobile/features/workforce/domain/workforce_models.dart';

const _venueId = 'venue-1';
const _guid = 'a1b2c3d4-0000-4000-8000-000000000001';

ToastConnection _connection({String status = 'connected', String? lastError}) =>
    ToastConnection(
      id: 'conn-1',
      venueId: _venueId,
      status: status,
      apiHostname: 'ws-sandbox-api.toasttab.com',
      clientId: 'old-client-1234',
      userAccessType: kToastMachineClient,
      restaurantGuid: _guid,
      lastError: lastError,
    );

class _FakeToastRepository implements ToastRepository {
  _FakeToastRepository({this.connection});

  ToastConnection? connection;
  final connects = <(String, String, String, String, String)>[];
  final links = <(String, String?)>[];
  var disconnects = 0;
  var employeeFetches = 0;
  var employees = const [
    ToastEmployee(
      guid: 'e1',
      firstName: 'Ada',
      lastName: 'Lovelace',
      linkedStaffId: 'user-1',
    ),
  ];

  @override
  Future<ToastConnection?> fetchConnection(String venueId) async => connection;

  @override
  Future<void> connect({
    required String venueId,
    required String apiHostname,
    required String clientId,
    required String clientSecret,
    required String userAccessType,
    required String restaurantGuid,
  }) async {
    connects
        .add((venueId, apiHostname, clientId, clientSecret, restaurantGuid));
    connection = ToastConnection(
      id: 'conn-1',
      venueId: venueId,
      status: 'connected',
      apiHostname: apiHostname,
      clientId: clientId,
      userAccessType: userAccessType,
      restaurantGuid: restaurantGuid,
    );
  }

  @override
  Future<void> disconnect(String venueId) async {
    disconnects++;
    connection = null;
  }

  @override
  Future<List<ToastEmployee>> fetchEmployees(String connectionId) async {
    employeeFetches++;
    return employees;
  }

  @override
  Future<List<ToastTimeEntry>> fetchRecentTimeEntries(
    String connectionId, {
    int days = 14,
  }) async =>
      const [];

  @override
  Future<void> syncNow(String venueId) async {}

  @override
  Future<ToastSalesReport> fetchSalesReport({
    required String venueId,
    required DateTime from,
    required DateTime to,
  }) async =>
      const ToastSalesReport(rows: [], daily: []);

  @override
  Future<void> link({
    required String venueId,
    required String employeeGuid,
    required String? staffId,
  }) async {
    links.add((employeeGuid, staffId));
    if (staffId == null) {
      employees = [
        for (final e in employees)
          if (e.guid != employeeGuid) e,
      ];
    }
  }
}

Future<void> _pump(WidgetTester tester, _FakeToastRepository repository) async {
  // Tall enough that the whole connect form is on screen.
  tester.view.physicalSize = const Size(800, 1400);
  tester.view.devicePixelRatio = 1;
  addTearDown(tester.view.reset);
  await tester.pumpWidget(
    ProviderScope(
      overrides: [
        toastRepositoryProvider.overrideWithValue(repository),
        activeVenueProvider.overrideWith(
          (ref) => Venue(
            id: _venueId,
            organizationId: 'org-1',
            name: 'The Lounge',
            createdAt: DateTime(2026),
          ),
        ),
        canManageActiveVenueProvider.overrideWith((ref) async => true),
        rosterForVenueProvider(_venueId).overrideWith(
          (ref) async => const [
            RosterMember(
              userId: 'user-1',
              role: 'staff',
              displayName: 'Ada L.',
            ),
            RosterMember(
              userId: 'user-2',
              role: 'staff',
              displayName: 'Grace H.',
            ),
          ],
        ),
      ],
      child: const MaterialApp(home: ToastScreen()),
    ),
  );
  await tester.pumpAndSettle();
}

void main() {
  testWidgets('says so when the hourly sync has stopped', (tester) async {
    ToastConnection synced(Duration ago) => ToastConnection(
          id: 'conn-1',
          venueId: _venueId,
          status: 'connected',
          apiHostname: 'ws-api.toasttab.com',
          clientId: 'client',
          userAccessType: 'TOAST_MACHINE_CLIENT',
          restaurantGuid: 'guid',
          lastSyncStatus: 'succeeded',
          lastSuccessfulSyncAt: DateTime.now().subtract(ago),
        );
    final repository = _FakeToastRepository()
      ..connection = synced(const Duration(hours: 1));
    await _pump(tester, repository);
    expect(find.text('Connected'), findsOneWidget);
    expect(find.textContaining('has stopped'), findsNothing);

    await tester.pumpWidget(const SizedBox());
    repository.connection = synced(const Duration(hours: 4));
    await _pump(tester, repository);
    expect(find.text('Sync is behind'), findsOneWidget);
    expect(find.textContaining('has stopped'), findsOneWidget);
  });

  testWidgets('a retained snapshot shows the prior successful refresh',
      (tester) async {
    final saved = ToastConnection.fromJson({
      'id': 'conn-1',
      'venue_id': _venueId,
      'status': 'connected',
      'api_hostname': 'ws-api.toasttab.com',
      'client_id': 'client',
      'user_access_type': kToastMachineClient,
      'restaurant_guid': _guid,
      'last_sync_status': 'partial',
      'last_sync_at': '2026-12-20T12:00:00Z',
      'last_successful_sync_at': '2026-12-10T12:00:00Z',
    });
    await _pump(tester, _FakeToastRepository(connection: saved));
    expect(find.text('Refresh incomplete'), findsOneWidget);
    expect(find.textContaining('Last successful refresh'), findsOneWidget);
    expect(saved.lastSuccessfulSyncAt, DateTime.utc(2026, 12, 10, 12));
    expect(find.textContaining('up to date'), findsNothing);
  });

  testWidgets('the connect form says what syncing stores', (tester) async {
    await _pump(tester, _FakeToastRepository());

    expect(find.text('Connect Toast'), findsOneWidget);
    expect(
      find.textContaining(
        'Syncing then stores hours, wages, tips and sales for people already in the app.',
      ),
      findsOneWidget,
    );
    expect(find.textContaining('does not read or change'), findsNothing);
    expect(find.widgetWithText(TextField, 'Restaurant GUID'), findsOneWidget);
  });

  testWidgets(
      'rejected credentials can be replaced without disconnecting, keeping the '
      'restaurant', (tester) async {
    final repository = _FakeToastRepository(
      connection: _connection(
        status: 'error',
        lastError: 'Toast rejected the stored credentials. Reconnect Toast '
            'with new credentials.',
      ),
    );
    await _pump(tester, repository);
    expect(find.text('Needs attention'), findsOneWidget);
    final fetchesBefore = repository.employeeFetches;

    await tester.tap(find.widgetWithText(TextButton, 'Update credentials'));
    await tester.pumpAndSettle();

    expect(find.text('Update Toast credentials'), findsOneWidget);
    expect(
      find.textContaining('Employee links, blocks and synced data are kept.'),
      findsOneWidget,
    );
    // The restaurant cannot be changed here: a different GUID would reset the synced data.
    expect(find.widgetWithText(TextField, 'Restaurant GUID'), findsNothing);
    expect(find.text(_guid), findsOneWidget);
    expect(
      find.text(
        'To use a different restaurant, disconnect Toast and connect again.',
      ),
      findsOneWidget,
    );

    await tester.enterText(
      find.widgetWithText(TextField, 'Client ID'),
      'new-client',
    );
    await tester.enterText(
      find.widgetWithText(TextField, 'Client Secret'),
      'new-secret',
    );
    await tester.tap(find.widgetWithText(FilledButton, 'Update credentials'));
    await tester.pumpAndSettle();

    expect(repository.connects, [
      (
        _venueId,
        'ws-sandbox-api.toasttab.com',
        'new-client',
        'new-secret',
        _guid,
      ),
    ]);
    expect(repository.disconnects, 0);
    expect(find.text('Toast credentials updated.'), findsOneWidget);
    // Back on the connected view, reloaded.
    expect(find.text('Update Toast credentials'), findsNothing);
    expect(find.text('Connected'), findsOneWidget);
    expect(find.text('Needs attention'), findsNothing);
    expect(repository.employeeFetches, greaterThan(fetchesBefore));
  });

  testWidgets(
      'Update credentials is in the menu of a healthy connection, and backing '
      'out changes nothing', (tester) async {
    final repository = _FakeToastRepository(connection: _connection());
    await _pump(tester, repository);
    expect(find.text('Connected'), findsOneWidget);
    expect(find.text('Update credentials'), findsNothing);

    await tester.tap(find.byType(PopupMenuButton<String>));
    await tester.pumpAndSettle();
    await tester.tap(find.text('Update credentials'));
    await tester.pumpAndSettle();
    expect(find.text('Update Toast credentials'), findsOneWidget);

    await tester.pageBack();
    await tester.pumpAndSettle();

    expect(find.text('Connected'), findsOneWidget);
    expect(repository.connects, isEmpty);
    expect(repository.disconnects, 0);
  });

  testWidgets('Remove and block asks for confirmation first', (tester) async {
    final repository = _FakeToastRepository(connection: _connection());
    await _pump(tester, repository);
    await tester.tap(find.text('Employees'));
    await tester.pumpAndSettle();

    Future<void> chooseRemove() async {
      await tester.tap(find.text('Ada Lovelace'));
      await tester.pumpAndSettle();
      await tester.tap(find.text('Remove and block from syncing'));
      await tester.pumpAndSettle();
    }

    await chooseRemove();
    expect(find.text('Remove and block Ada Lovelace?'), findsOneWidget);
    expect(
      find.textContaining('synced Toast hours, wages, sales and tips'),
      findsOneWidget,
    );
    expect(
      find.textContaining('can only be undone by disconnecting Toast'),
      findsOneWidget,
    );
    await tester.tap(find.widgetWithText(TextButton, 'Cancel'));
    await tester.pumpAndSettle();
    expect(repository.links, isEmpty);
    expect(find.text('Ada Lovelace'), findsOneWidget);

    await chooseRemove();
    await tester.tap(find.widgetWithText(FilledButton, 'Remove and block'));
    await tester.pumpAndSettle();
    expect(repository.links, [('e1', null)]);
    expect(find.text('Ada Lovelace'), findsNothing);
  });

  testWidgets('moving a link says who loses it, and asks first',
      (tester) async {
    final repository = _FakeToastRepository(connection: _connection())
      ..employees = const [
        ToastEmployee(
          guid: 'e1',
          firstName: 'Ada',
          lastName: 'Lovelace',
          linkedStaffId: 'user-1',
        ),
        ToastEmployee(guid: 'e2', firstName: 'A.', lastName: 'King'),
      ];
    await _pump(tester, repository);
    await tester.tap(find.text('Employees'));
    await tester.pumpAndSettle();
    Future<void> choose(String member) async {
      await tester.tap(find.text('A. King'));
      await tester.pumpAndSettle();
      expect(
        find.text('staff · linked to Ada Lovelace in Toast'),
        findsOneWidget,
      );
      await tester.tap(find.text(member).last);
      await tester.pumpAndSettle();
    }

    await choose('Ada L.');
    expect(find.text('Move Ada L. to A. King?'), findsOneWidget);
    await tester.tap(find.widgetWithText(TextButton, 'Cancel'));
    await tester.pumpAndSettle();
    expect(repository.links, isEmpty);

    await choose('Ada L.');
    await tester.tap(find.widgetWithText(FilledButton, 'Move link'));
    await tester.pumpAndSettle();
    await choose('Grace H.');
    expect(repository.links, [('e2', 'user-1'), ('e2', 'user-2')]);
  });
}
