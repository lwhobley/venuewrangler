import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:supabase_flutter/supabase_flutter.dart' show PostgrestException;
import 'package:venuewrangler_mobile/features/crm/application/crm_providers.dart';
import 'package:venuewrangler_mobile/features/crm/data/crm_repository.dart';
import 'package:venuewrangler_mobile/features/crm/domain/crm_beo.dart';
import 'package:venuewrangler_mobile/features/crm/domain/crm_beo_charge.dart';
import 'package:venuewrangler_mobile/features/crm/domain/crm_contract.dart';
import 'package:venuewrangler_mobile/features/crm/domain/crm_lead.dart';
import 'package:venuewrangler_mobile/features/crm/presentation/crm_lead_detail_screen.dart';
import 'package:venuewrangler_mobile/features/crm/presentation/crm_screen.dart';
import 'package:venuewrangler_mobile/features/venues/application/venues_providers.dart';
import 'package:venuewrangler_mobile/features/venues/domain/venue.dart';
import 'package:venuewrangler_mobile/features/venues/domain/venue_clock.dart';

import '../guests_reservations/spring_forward_gap.dart';

class _FakeCrmRepository implements CrmRepository {
  _FakeCrmRepository({List<CrmBeo>? beos, List<CrmBeoCharge>? charges})
      : _beos = beos ?? [],
        _charges = charges ?? [];

  final List<CrmBeo> _beos;
  final List<CrmBeoCharge> _charges;
  List<CrmLead> leads = [];
  List<CrmNote> notes = [];

  /// Calls recorded by the write methods below; each awaits [pending] when it is set.
  final leadStatuses = <String>[];
  final beoStatuses = <String>[];
  final chargeRequestIds = <String?>[];
  final leadRequestIds = <String?>[];
  int? createdLeadValue;
  final noteRequestIds = <String?>[];
  final beoRequestIds = <String?>[];
  final contractStatuses = <String>[];
  Future<void> Function()? pending;

  @override
  Future<List<CrmLead>> getLeads({
    required String venueId,
    String? search,
  }) async =>
      leads;

  @override
  Future<CrmLead> createLead({
    String? requestId,
    required String venueId,
    required String fullName,
    String? email,
    String? phone,
    String? company,
    String? source,
    int? estimatedValueCents,
  }) async {
    leadRequestIds.add(requestId);
    createdLeadValue = estimatedValueCents;
    await pending?.call();
    return CrmLead(
      id: requestId ?? 'lead-new',
      venueId: venueId,
      fullName: fullName,
      status: 'new',
      createdAt: DateTime.utc(2026, 10, 7),
      updatedAt: DateTime.utc(2026, 10, 7),
    );
  }

  @override
  Future<void> updateLeadStatus({
    required String leadId,
    required String status,
  }) async {
    leadStatuses.add(status);
    await pending?.call();
  }

  @override
  Future<List<CrmNote>> getNotes({required String leadId}) async => notes;

  @override
  Future<void> addNote({
    String? requestId,
    required String venueId,
    required String leadId,
    required String text,
  }) async {
    noteRequestIds.add(requestId);
    await pending?.call();
  }

  @override
  Future<List<CrmActivityLogEntry>> getActivity({
    required String leadId,
    int limit = 50,
  }) async =>
      [];

  @override
  Future<List<CrmBeo>> getBeos({required String venueId}) async =>
      List.of(_beos);

  /// Thrown by [updateBeo] while set.
  Object? updateError;

  @override
  Future<void> updateBeo({
    required CrmBeo original,
    required CrmBeo edited,
  }) async {
    if (updateError != null) throw updateError!;
    _beos[_beos.indexWhere((b) => b.id == original.id)] = edited;
  }

  @override
  Future<CrmBeo> createBeo({
    String? requestId,
    required String venueId,
    String? leadId,
    required String eventName,
    DateTime? eventDate,
    int? guestCount,
    String? venueSpace,
  }) async {
    beoRequestIds.add(requestId);
    await pending?.call();
    return CrmBeo(
      id: requestId ?? 'beo-new',
      venueId: venueId,
      eventName: eventName,
      status: 'draft',
      createdAt: DateTime.utc(2026, 10, 7),
      updatedAt: DateTime.utc(2026, 10, 7),
    );
  }

  @override
  Future<void> updateBeoStatus({
    required String beoId,
    required String status,
  }) async {
    beoStatuses.add(status);
    await pending?.call();
  }

  @override
  Future<List<CrmBeoCharge>> getBeoCharges({required String beoId}) async =>
      _charges;

  @override
  Future<void> addBeoCharge({
    String? requestId,
    required String beoId,
    required String venueId,
    required String description,
    required String category,
    required int amountCents,
  }) async {
    chargeRequestIds.add(requestId);
    await pending?.call();
  }

  @override
  Future<void> deleteBeoCharge({required String chargeId}) =>
      throw UnimplementedError();

  @override
  Future<({String contractId, bool alreadyExisted})> convertBeoToContract({
    required String beoId,
  }) =>
      throw UnimplementedError();

  List<CrmContract> contracts = [];
  final signatures =
      <({String contractId, String name, bool fully, String? note})>[];

  @override
  Future<List<CrmContract>> getContracts({required String venueId}) async =>
      contracts;

  @override
  Future<void> updateContractStatus({
    required String contractId,
    required String status,
  }) async {
    contractStatuses.add(status);
    await pending?.call();
  }

  @override
  Future<void> recordContractSignature({
    required String contractId,
    required String signerName,
    bool fullySigned = true,
    String? note,
  }) async {
    signatures.add(
      (
        contractId: contractId,
        name: signerName,
        fully: fullySigned,
        note: note
      ),
    );
  }

  @override
  Future<List<CrmForecastRow>> getForecast({required String venueId}) async =>
      [];

  @override
  Future<List<CrmStaleLead>> getStaleLeads({
    required String venueId,
    int days = 5,
  }) async =>
      [];

  @override
  Future<void> sendTemplateEmail({
    required String templateId,
    String? leadId,
    String? beoId,
    required String to,
  }) =>
      throw UnimplementedError();
}

void main() {
  final testVenue = Venue(
    id: 'venue-1',
    organizationId: 'org-1',
    name: 'Venue 1',
    createdAt: DateTime.now(),
  );

  testWidgets('shows an empty state when the venue has no BEOs',
      (tester) async {
    final fakeRepo = _FakeCrmRepository(beos: []);

    await tester.pumpWidget(
      ProviderScope(
        overrides: [
          activeVenueProvider.overrideWith((ref) => testVenue),
          crmRepositoryProvider.overrideWithValue(fakeRepo),
        ],
        child: const MaterialApp(home: CrmScreen()),
      ),
    );
    await tester.pumpAndSettle();

    await tester.tap(find.text('BEOs'));
    await tester.pumpAndSettle();

    expect(find.text('No BEOs yet.'), findsOneWidget);
  });

  testWidgets('opens a formatted BEO with details and recorded charges',
      (tester) async {
    final now = DateTime.utc(2026, 10, 7);
    final fakeRepo = _FakeCrmRepository(
      beos: [
        CrmBeo(
          id: 'beo-1',
          venueId: testVenue.id,
          eventName: 'Founders Dinner',
          eventDate: now,
          eventType: 'Private dinner',
          guestCount: 40,
          venueSpace: 'Main dining',
          setupStyle: 'Banquet rounds',
          fbMinimumCents: 200000,
          menuAppetizers: 'Passed canapés',
          menuEntrees: 'Steak and mushroom risotto',
          menuDesserts: 'Chocolate tart',
          menuBarPackage: 'Hosted bar',
          specialRequirements: 'Nut-free table',
          internalNotes: 'Vendor load-in at 16:00',
          status: 'confirmed',
          createdAt: now,
          updatedAt: now,
        ),
      ],
      charges: [
        CrmBeoCharge(
          id: 'charge-1',
          beoId: 'beo-1',
          venueId: testVenue.id,
          description: 'Dinner package',
          category: 'food',
          amountCents: 250000,
        ),
        CrmBeoCharge(
          id: 'charge-2',
          beoId: 'beo-1',
          venueId: testVenue.id,
          description: 'Courtesy discount',
          category: 'discount',
          amountCents: 10000,
        ),
      ],
    );

    await tester.pumpWidget(
      ProviderScope(
        overrides: [
          activeVenueProvider.overrideWith((ref) => testVenue),
          crmRepositoryProvider.overrideWithValue(fakeRepo),
        ],
        child: const MaterialApp(home: CrmScreen()),
      ),
    );
    await tester.pumpAndSettle();
    await tester.tap(find.text('BEOs'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('Founders Dinner'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('View BEO'));
    await tester.pumpAndSettle();

    expect(find.text('Banquet event order'), findsOneWidget);
    expect(find.text('Passed canapés'), findsOneWidget);
    expect(find.text('Nut-free table'), findsOneWidget);
    expect(find.text('Dinner package'), findsOneWidget);
    expect(find.text('Courtesy discount'), findsOneWidget);
    expect(find.text('\$2,400.00'), findsOneWidget);
    expect(
      find.text('The minimum is a commitment, not an additional charge.'),
      findsOneWidget,
    );
  });

  testWidgets('signed states are only offered through the signature action',
      (tester) async {
    final now = DateTime.utc(2026, 10, 7);
    final fakeRepo = _FakeCrmRepository(beos: [])
      ..contracts = [
        CrmContract(
          id: 'contract-1',
          venueId: testVenue.id,
          contractNumber: 'CT-1',
          eventName: 'Gala',
          status: 'sent',
          createdAt: now,
          updatedAt: now,
        ),
      ];

    await tester.pumpWidget(
      ProviderScope(
        overrides: [
          activeVenueProvider.overrideWith((ref) => testVenue),
          crmRepositoryProvider.overrideWithValue(fakeRepo),
        ],
        child: const MaterialApp(home: CrmScreen()),
      ),
    );
    await tester.pumpAndSettle();
    await tester.tap(find.text('Contracts'));
    await tester.pumpAndSettle();
    await tester.tap(find.byType(PopupMenuButton<String>));
    await tester.pumpAndSettle();

    expect(find.text('Record client signature…'), findsOneWidget);
    expect(find.text('fully_signed'), findsNothing);
    expect(find.text('partially_signed'), findsNothing);
    expect(find.text('cancelled'), findsOneWidget);
  });

  // The database refuses every other move once a client signature is on the contract.
  for (final (status, signed, offered, canSign) in [
    ('partially_signed', true, {'cancelled', 'disputed'}, true),
    ('fully_signed', true, {'cancelled', 'disputed'}, false),
    ('disputed', true, {'cancelled'}, false),
    // An older row can have the status without the date.
    ('partially_signed', false, {'cancelled', 'disputed'}, true),
    (
      'sent',
      false,
      {'draft', 'viewed', 'expired', 'cancelled', 'disputed'},
      true
    ),
  ]) {
    testWidgets(
        'a $status contract (signature date: $signed) offers only the states '
        'the server accepts', (tester) async {
      final contract = CrmContract.fromJson({
        'id': 'contract-1',
        'venue_id': testVenue.id,
        'contract_number': 'CT-1',
        'status': status,
        'client_signature_date': signed ? '2026-10-08T12:00:00Z' : null,
        'created_at': '2026-10-07T12:00:00Z',
        'updated_at': '2026-10-07T12:00:00Z',
      });
      await tester.pumpWidget(
        ProviderScope(
          overrides: [
            activeVenueProvider.overrideWith((ref) => testVenue),
            crmRepositoryProvider.overrideWithValue(
              _FakeCrmRepository()..contracts = [contract],
            ),
          ],
          child: const MaterialApp(home: CrmScreen()),
        ),
      );
      await tester.pumpAndSettle();
      await tester.tap(find.text('Contracts'));
      await tester.pumpAndSettle();
      await tester.tap(find.byType(PopupMenuButton<String>));
      await tester.pumpAndSettle();

      final items = tester
          .widgetList<PopupMenuItem<String>>(find.byType(PopupMenuItem<String>))
          .map((item) => (item.child! as Text).data)
          .toSet();
      expect(items, {
        if (canSign) 'Record client signature…',
        ...offered,
      });
    });
  }

  testWidgets('recording a signature sends the signer and the evidence note',
      (tester) async {
    final now = DateTime.utc(2026, 10, 7);
    final fakeRepo = _FakeCrmRepository(beos: [])
      ..contracts = [
        CrmContract(
          id: 'contract-1',
          venueId: testVenue.id,
          contractNumber: 'CT-1',
          status: 'sent',
          createdAt: now,
          updatedAt: now,
        ),
      ];

    await tester.pumpWidget(
      ProviderScope(
        overrides: [
          activeVenueProvider.overrideWith((ref) => testVenue),
          crmRepositoryProvider.overrideWithValue(fakeRepo),
        ],
        child: const MaterialApp(home: CrmScreen()),
      ),
    );
    await tester.pumpAndSettle();
    await tester.tap(find.text('Contracts'));
    await tester.pumpAndSettle();
    await tester.tap(find.byType(PopupMenuButton<String>));
    await tester.pumpAndSettle();
    await tester.tap(find.text('Record client signature…'));
    await tester.pumpAndSettle();

    // A too-short name is rejected before anything is sent.
    await tester.enterText(
      find.widgetWithText(TextField, 'Signer full name'),
      'x',
    );
    await tester.tap(find.text('Record signature'));
    await tester.pumpAndSettle();
    expect(fakeRepo.signatures, isEmpty);
    expect(find.text("Enter the signer's full name."), findsOneWidget);

    await tester.enterText(
      find.widgetWithText(TextField, 'Signer full name'),
      'Pat Client',
    );
    await tester.enterText(
      find.widgetWithText(TextField, 'Note (optional, e.g. signed in person)'),
      'signed in person',
    );
    await tester.tap(find.text('Record signature'));
    await tester.pumpAndSettle();

    expect(
      fakeRepo.signatures.single,
      (
        contractId: 'contract-1',
        name: 'Pat Client',
        fully: true,
        note: 'signed in person',
      ),
    );
  });
  Future<void> pumpCrm(
    WidgetTester tester,
    _FakeCrmRepository repo, {
    Venue? venue,
  }) async {
    await tester.pumpWidget(
      ProviderScope(
        overrides: [
          activeVenueProvider.overrideWith((ref) => venue ?? testVenue),
          crmRepositoryProvider.overrideWithValue(repo),
        ],
        child: const MaterialApp(home: CrmScreen()),
      ),
    );
    await tester.pumpAndSettle();
  }

  CrmLead lead({int? estimatedValueCents}) => CrmLead(
        id: 'lead-1',
        venueId: testVenue.id,
        fullName: 'Pat Client',
        status: 'new',
        estimatedValueCents: estimatedValueCents,
        createdAt: DateTime.utc(2026, 10, 7),
        updatedAt: DateTime.utc(2026, 10, 7),
      );

  CrmBeo draftBeo() => CrmBeo(
        id: 'beo-1',
        venueId: testVenue.id,
        eventName: 'Founders Dinner',
        eventDate: DateTime.utc(2026, 10, 7),
        status: 'draft',
        createdAt: DateTime.utc(2026, 10, 7),
        updatedAt: DateTime.utc(2026, 10, 7),
      );

  testWidgets('a lead value keeps its cents', (tester) async {
    final repo = _FakeCrmRepository()..leads = [lead(estimatedValueCents: 150)];
    await pumpCrm(tester, repo);

    expect(find.text('\$1.50'), findsOneWidget);
  });

  testWidgets('a new lead takes an optional estimated value', (tester) async {
    final repo = _FakeCrmRepository();
    await pumpCrm(tester, repo);
    await tester.tap(find.byIcon(Icons.person_add_alt_1_outlined));
    await tester.pumpAndSettle();
    final value = find.widgetWithText(TextField, 'Estimated value (optional)');
    await tester.enterText(
      find.widgetWithText(TextField, 'Full name'),
      'Pat Client',
    );
    await tester.enterText(value, '12.345');
    await tester.tap(find.widgetWithText(FilledButton, 'Create'));
    await tester.pumpAndSettle();
    expect(
      find.text('Enter a positive value, up to 2 decimals'),
      findsOneWidget,
    );
    expect(repo.leadRequestIds, isEmpty);

    await tester.enterText(value, '2500.5');
    await tester.tap(find.widgetWithText(FilledButton, 'Create'));
    await tester.pumpAndSettle();
    expect(repo.createdLeadValue, 250050);
  });

  group('editing a BEO', () {
    const venueClock = VenueClock('Asia/Tokyo');
    CrmBeo undated() => CrmBeo(
          id: 'beo-1',
          venueId: testVenue.id,
          eventName: 'Founders Dinner',
          guestCount: 40,
          menuEntrees: 'Risotto',
          status: 'draft',
          createdAt: DateTime.utc(2026, 10, 7),
          updatedAt: DateTime.utc(2026, 10, 7),
        );

    Future<void> openTile(WidgetTester tester, _FakeCrmRepository repo) async {
      await pumpCrm(
        tester,
        repo,
        venue: Venue(
          id: testVenue.id,
          organizationId: 'org-1',
          name: 'Venue 1',
          timezone: venueClock.timezoneId,
          createdAt: DateTime(2026),
        ),
      );
      await tester.tap(find.text('BEOs'));
      await tester.pumpAndSettle();
      await tester.tap(find.text('Founders Dinner'));
      await tester.pumpAndSettle();
    }

    testWidgets('an undated BEO can be given a date and then confirmed',
        (tester) async {
      final beos = [undated()];
      final repo = _FakeCrmRepository(beos: beos);
      await openTile(tester, repo);
      await tester.tap(find.text('Confirm'));
      await tester.pumpAndSettle();
      expect(repo.beoStatuses, isEmpty);
      tester
          .state<ScaffoldMessengerState>(find.byType(ScaffoldMessenger))
          .clearSnackBars();
      await tester.pumpAndSettle();

      final day = venueClock.now.add(const Duration(days: 20));
      final wall = DateTime.utc(day.year, day.month, day.day, 19, 30);
      await tester.tap(find.text('Edit'));
      await tester.pumpAndSettle();
      await tester.tap(find.text('Event date and start time'));
      await tester.pumpAndSettle();
      await enterPickedDateTime(tester, wall);
      await tester.tap(find.widgetWithText(FilledButton, 'Save'));
      await tester.pumpAndSettle();

      expect(find.text('Edit BEO'), findsNothing);
      expect(beos.single.eventDate, venueClock.instant(wall));
      // Details that were not touched are kept.
      expect(beos.single.guestCount, 40);
      expect(beos.single.menuEntrees, 'Risotto');
      await tester.tap(find.text('Confirm'));
      await tester.pumpAndSettle();
      expect(repo.beoStatuses, ['confirmed']);
    });

    testWidgets('the detail screen shows what was saved', (tester) async {
      final repo = _FakeCrmRepository(beos: [undated()]);
      await openTile(tester, repo);
      await tester.tap(find.text('View BEO'));
      await tester.pumpAndSettle();
      await tester.tap(find.byTooltip('Edit BEO'));
      await tester.pumpAndSettle();
      await tester.enterText(find.widgetWithText(TextField, 'Space'), 'Loft');
      await tester.enterText(
        find.widgetWithText(TextField, 'Guest count'),
        '0',
      );
      await tester.tap(find.widgetWithText(FilledButton, 'Save'));
      await tester.pumpAndSettle();
      expect(find.text('Enter a positive guest count'), findsOneWidget);
      await tester.enterText(
        find.widgetWithText(TextField, 'Guest count'),
        '55',
      );
      await tester.tap(find.widgetWithText(FilledButton, 'Save'));
      await tester.pumpAndSettle();

      expect(find.text('Loft'), findsOneWidget);
      expect(find.text('55'), findsOneWidget);
    });

    testWidgets('a clash with another booking is explained', (tester) async {
      final repo = _FakeCrmRepository(beos: [undated()])
        ..updateError = const PostgrestException(
          message: 'reservation_hold_conflict: the requested event window is '
              'already held',
          code: '23505',
        );
      await openTile(tester, repo);
      await tester.tap(find.text('Edit'));
      await tester.pumpAndSettle();
      await tester.tap(find.widgetWithText(FilledButton, 'Save'));
      await tester.pumpAndSettle();
      expect(find.textContaining('This time overlaps'), findsOneWidget);
      expect(find.text('Edit BEO'), findsOneWidget);
    });
  });

  testWidgets('a BEO start inside the spring-forward gap is refused',
      (tester) async {
    final gap = nextSpringForwardGap();
    final repo = _FakeCrmRepository();
    await pumpCrm(
      tester,
      repo,
      venue: Venue(
        id: 'venue-1',
        organizationId: 'org-1',
        name: 'Venue 1',
        timezone: gap.zone,
        createdAt: DateTime(2026),
      ),
    );
    await tester.tap(find.text('BEOs'));
    await tester.pumpAndSettle();
    await tester.tap(find.byIcon(Icons.event_note_outlined));
    await tester.pumpAndSettle();
    await tester.enterText(
      find.widgetWithText(TextField, 'Event name'),
      'Gala',
    );
    await tester.tap(find.text('Event date and start time (optional)'));
    await tester.pumpAndSettle();
    await enterPickedDateTime(tester, gap.wall);
    await tester.tap(find.widgetWithText(FilledButton, 'Create'));
    await tester.pumpAndSettle();

    // Refused before the repository is asked.
    expect(find.text(springForwardGapMessage), findsOneWidget);
    expect(find.text('New BEO'), findsOneWidget);
    expect(repo.beoRequestIds, isEmpty);
  });

  testWidgets(
      'a contract status picked while another is being saved is not sent',
      (tester) async {
    final inFlight = Completer<void>();
    final repo = _FakeCrmRepository()
      ..contracts = [
        CrmContract(
          id: 'contract-1',
          venueId: testVenue.id,
          contractNumber: 'CT-1',
          status: 'sent',
          createdAt: DateTime.utc(2026, 10, 7),
          updatedAt: DateTime.utc(2026, 10, 7),
        ),
      ]
      ..pending = () => inFlight.future;
    await pumpCrm(tester, repo);
    await tester.tap(find.text('Contracts'));
    await tester.pumpAndSettle();

    Future<void> chooseStatus(String status) async {
      await tester.tap(find.byType(PopupMenuButton<String>));
      await tester.pumpAndSettle();
      await tester.tap(find.text(status).last);
      await tester.pumpAndSettle();
    }

    await chooseStatus('viewed');
    await chooseStatus('cancelled');
    expect(repo.contractStatuses, ['viewed']);

    // The menu works again after a success, and after a failure.
    inFlight.complete();
    await tester.pumpAndSettle();
    repo.pending = () async => throw TimeoutException('Response lost');
    await chooseStatus('viewed');
    expect(find.text('Could not update contract status.'), findsOneWidget);
    repo.pending = null;
    await chooseStatus('viewed');
    expect(repo.contractStatuses, ['viewed', 'viewed', 'viewed']);
  });

  testWidgets('retrying a failed lead reuses its request ID', (tester) async {
    final repo = _FakeCrmRepository()
      ..pending = () async => throw TimeoutException('Response lost');
    await pumpCrm(tester, repo);
    await tester.tap(find.byIcon(Icons.person_add_alt_1_outlined));
    await tester.pumpAndSettle();
    await tester.enterText(
      find.widgetWithText(TextField, 'Full name'),
      'Pat Client',
    );

    await tester.tap(find.widgetWithText(FilledButton, 'Create'));
    await tester.pumpAndSettle();
    // The form stays open with what was typed, so the retry is the same request.
    expect(find.text('New lead'), findsOneWidget);
    repo.pending = null;
    await tester.tap(find.widgetWithText(FilledButton, 'Create'));
    await tester.pumpAndSettle();

    expect(find.text('New lead'), findsNothing);
    expect(repo.leadRequestIds, hasLength(2));
    expect(repo.leadRequestIds.first, isNotNull);
    expect(repo.leadRequestIds.last, repo.leadRequestIds.first);
  });

  testWidgets('retrying a failed BEO reuses its request ID', (tester) async {
    final repo = _FakeCrmRepository()
      ..pending = () async => throw TimeoutException('Response lost');
    await pumpCrm(tester, repo);
    await tester.tap(find.text('BEOs'));
    await tester.pumpAndSettle();
    await tester.tap(find.byIcon(Icons.event_note_outlined));
    await tester.pumpAndSettle();
    await tester.enterText(
      find.widgetWithText(TextField, 'Event name'),
      'Gala',
    );

    await tester.tap(find.widgetWithText(FilledButton, 'Create'));
    await tester.pumpAndSettle();
    expect(find.text('New BEO'), findsOneWidget);
    repo.pending = null;
    await tester.tap(find.widgetWithText(FilledButton, 'Create'));
    await tester.pumpAndSettle();

    expect(find.text('New BEO'), findsNothing);
    expect(repo.beoRequestIds, hasLength(2));
    expect(repo.beoRequestIds.first, isNotNull);
    expect(repo.beoRequestIds.last, repo.beoRequestIds.first);
  });

  testWidgets('a second tap on Confirm while the first is in flight is ignored',
      (tester) async {
    final inFlight = Completer<void>();
    final repo = _FakeCrmRepository(beos: [draftBeo()])
      ..pending = () => inFlight.future;
    await pumpCrm(tester, repo);
    await tester.tap(find.text('BEOs'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('Founders Dinner'));
    await tester.pumpAndSettle();

    await tester.tap(find.text('Confirm'));
    await tester.tap(find.text('Confirm'));
    await tester.pump();
    // Cancel is held back too: it would race the confirm.
    await tester.tap(find.text('Cancel'));
    await tester.pumpAndSettle();
    expect(find.text('Cancel this event?'), findsNothing);
    expect(repo.beoStatuses, ['confirmed']);

    inFlight.complete();
    await tester.pumpAndSettle();
    await tester.tap(find.text('Confirm'));
    await tester.pumpAndSettle();
    expect(repo.beoStatuses, ['confirmed', 'confirmed']);
  });

  testWidgets('retrying a failed BEO charge reuses its request ID',
      (tester) async {
    final repo = _FakeCrmRepository(beos: [draftBeo()])
      ..pending = () async => throw TimeoutException('Response lost');
    await pumpCrm(tester, repo);
    await tester.tap(find.text('BEOs'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('Founders Dinner'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('View BEO'));
    await tester.pumpAndSettle();
    await tester.ensureVisible(find.text('Add charge'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('Add charge'));
    await tester.pumpAndSettle();
    await tester.enterText(
      find.widgetWithText(TextFormField, 'Description'),
      'Linen rental',
    );
    await tester.enterText(
      find.widgetWithText(TextFormField, 'Amount'),
      '45.5',
    );

    await tester.tap(find.widgetWithText(FilledButton, 'Add'));
    await tester.pumpAndSettle();
    // The form stays open with what was typed, so the retry is the same request.
    expect(find.text('Could not add charge.'), findsOneWidget);
    repo.pending = null;
    await tester.tap(find.widgetWithText(FilledButton, 'Add'));
    await tester.pumpAndSettle();

    expect(find.text('Add BEO charge'), findsNothing);
    expect(repo.chargeRequestIds, hasLength(2));
    expect(repo.chargeRequestIds.first, isNotNull);
    expect(repo.chargeRequestIds.last, repo.chargeRequestIds.first);
  });

  group('lead detail', () {
    Future<void> pumpLead(
      WidgetTester tester,
      _FakeCrmRepository repo, {
      String timezone = 'UTC',
    }) async {
      await tester.pumpWidget(
        ProviderScope(
          overrides: [
            activeVenueProvider.overrideWith(
              (ref) => Venue(
                id: 'venue-1',
                organizationId: 'org-1',
                name: 'Venue 1',
                timezone: timezone,
                createdAt: DateTime(2026),
              ),
            ),
            crmRepositoryProvider.overrideWithValue(repo),
          ],
          child: MaterialApp(home: CrmLeadDetailScreen(lead: lead())),
        ),
      );
      await tester.pumpAndSettle();
    }

    Future<void> chooseStatus(WidgetTester tester, String status) async {
      await tester.tap(find.byType(DropdownButton<String>));
      await tester.pumpAndSettle();
      await tester.tap(find.text(status).last);
      await tester.pumpAndSettle();
    }

    testWidgets('a status picked while another is being saved is not sent',
        (tester) async {
      final inFlight = Completer<void>();
      final repo = _FakeCrmRepository()..pending = () => inFlight.future;
      await pumpLead(tester, repo);

      await chooseStatus(tester, 'contacted');
      await chooseStatus(tester, 'qualified');
      expect(repo.leadStatuses, ['contacted']);

      inFlight.complete();
      await tester.pumpAndSettle();
      await chooseStatus(tester, 'qualified');
      expect(repo.leadStatuses, ['contacted', 'qualified']);
    });

    testWidgets('retrying a failed note reuses its request ID', (tester) async {
      final repo = _FakeCrmRepository()
        ..pending = () async => throw TimeoutException('Response lost');
      await pumpLead(tester, repo);
      await tester.tap(find.byIcon(Icons.add_comment_outlined));
      await tester.pumpAndSettle();
      await tester.enterText(find.byType(TextField), 'Called back');

      await tester.tap(find.widgetWithText(FilledButton, 'Add'));
      await tester.pumpAndSettle();
      // The dialog stays open with what was typed, so the retry is the same request.
      expect(find.text('Add note'), findsOneWidget);
      expect(find.text('Called back'), findsOneWidget);
      repo.pending = null;
      await tester.tap(find.widgetWithText(FilledButton, 'Add'));
      await tester.pumpAndSettle();

      expect(find.text('Add note'), findsNothing);
      expect(repo.noteRequestIds, hasLength(2));
      expect(repo.noteRequestIds.first, isNotNull);
      expect(repo.noteRequestIds.last, repo.noteRequestIds.first);
    });

    testWidgets('note times are shown on the venue clock', (tester) async {
      final repo = _FakeCrmRepository()
        ..notes = [
          CrmNote(
            id: 'note-1',
            leadId: 'lead-1',
            text: 'Called back',
            // 10:30 the next morning in Auckland (NZST, UTC+12).
            createdAt: DateTime.utc(2026, 6, 10, 22, 30),
          ),
        ];
      await pumpLead(tester, repo, timezone: 'Pacific/Auckland');

      expect(find.text('Jun 11, 2026 10:30 AM'), findsOneWidget);
    });
  });
}
