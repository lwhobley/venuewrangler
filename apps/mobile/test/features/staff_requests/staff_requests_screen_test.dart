import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:supabase_flutter/supabase_flutter.dart';
import 'package:venuewrangler_mobile/core/auth/auth_providers.dart';
import 'package:venuewrangler_mobile/features/staff_requests/application/staff_requests_providers.dart';
import 'package:venuewrangler_mobile/features/staff_requests/data/staff_requests_repository.dart';
import 'package:venuewrangler_mobile/features/staff_requests/domain/staff_request.dart';
import 'package:venuewrangler_mobile/features/staff_requests/presentation/staff_requests_screen.dart';
import 'package:venuewrangler_mobile/features/venues/application/venues_providers.dart';
import 'package:venuewrangler_mobile/features/venues/domain/venue.dart';

class _FakeStaffRequestsRepository implements StaffRequestsRepository {
  _FakeStaffRequestsRepository(this.requests);

  List<StaffRequest> requests;
  String? lastCreatedTitle;
  StaffRequestKind? lastCreatedKind;
  String? lastCancelledId;
  String? lastReviewedId;
  StaffRequestStatus? lastReviewedStatus;
  String? lastResponseNotes;

  @override
  Future<List<StaffRequest>> fetchRequestsForVenue(String venueId) async =>
      requests;

  @override
  Future<void> createRequest({
    String? requestId,
    required String venueId,
    required StaffRequestKind kind,
    required String title,
    String details = '',
    String? requestedForDate,
    String? requestedRangeStart,
    String? requestedRangeEnd,
    String? requestedShiftId,
  }) async {
    createRequestIds.add(requestId);
    if (createError != null) throw createError!;
    lastCreatedTitle = title;
    lastCreatedKind = kind;
  }

  /// Thrown by [reviewRequest] when set.
  Object? reviewError;

  final createRequestIds = <String?>[];

  /// Thrown by [createRequest] when set, after the attempt is recorded.
  Object? createError;

  @override
  Future<void> cancelRequest(String requestId) async {
    cancels++;
    lastCancelledId = requestId;
    await cancelGate?.future;
  }

  int cancels = 0;

  /// Holds [cancelRequest] open when set.
  Completer<void>? cancelGate;

  @override
  Future<void> reviewRequest({
    required String requestId,
    required StaffRequestStatus status,
    String? responseNotes,
  }) async {
    if (reviewError != null) throw reviewError!;
    lastReviewedId = requestId;
    lastReviewedStatus = status;
    lastResponseNotes = responseNotes;
  }
}

final _testVenue = Venue(
  id: 'v1',
  organizationId: 'o1',
  name: 'Test Venue',
  createdAt: DateTime(2026),
);

StaffRequest _makeRequest({
  required String id,
  required String title,
  StaffRequestKind kind = StaffRequestKind.timeOff,
  StaffRequestStatus status = StaffRequestStatus.pending,
  String userId = 'u1',
}) =>
    StaffRequest(
      id: id,
      venueId: 'v1',
      organizationId: 'o1',
      userId: userId,
      kind: kind,
      status: status,
      title: title,
      createdAt: DateTime(2026),
      updatedAt: DateTime(2026),
    );

void main() {
  testWidgets('shows empty state when no staff requests', (tester) async {
    final fakeRepo = _FakeStaffRequestsRepository([]);

    await tester.pumpWidget(
      ProviderScope(
        overrides: [
          activeVenueProvider.overrideWith((ref) => _testVenue),
          currentUserIdProvider.overrideWithValue('u1'),
          staffRequestsRepositoryProvider.overrideWithValue(fakeRepo),
        ],
        child: const MaterialApp(home: StaffRequestsScreen()),
      ),
    );
    await tester.pumpAndSettle();

    expect(find.text('No staff requests yet.'), findsOneWidget);
  });

  testWidgets('lists requests and displays kind and status', (tester) async {
    final fakeRepo = _FakeStaffRequestsRepository([
      _makeRequest(
        id: 'r1',
        title: 'Doctor appointment',
        kind: StaffRequestKind.timeOff,
        status: StaffRequestStatus.pending,
      ),
    ]);

    await tester.pumpWidget(
      ProviderScope(
        overrides: [
          activeVenueProvider.overrideWith((ref) => _testVenue),
          currentUserIdProvider.overrideWithValue('u1'),
          staffRequestsRepositoryProvider.overrideWithValue(fakeRepo),
        ],
        child: const MaterialApp(home: StaffRequestsScreen()),
      ),
    );
    await tester.pumpAndSettle();

    expect(find.text('Doctor appointment'), findsOneWidget);
    expect(find.text('Time Off • Pending'), findsOneWidget);
  });

  testWidgets('creating a staff request from dialog calls repository',
      (tester) async {
    final fakeRepo = _FakeStaffRequestsRepository([]);

    await tester.pumpWidget(
      ProviderScope(
        overrides: [
          activeVenueProvider.overrideWith((ref) => _testVenue),
          currentUserIdProvider.overrideWithValue('u1'),
          staffRequestsRepositoryProvider.overrideWithValue(fakeRepo),
        ],
        child: const MaterialApp(home: StaffRequestsScreen()),
      ),
    );
    await tester.pumpAndSettle();

    final fab = find.byType(FloatingActionButton);
    expect(fab, findsOneWidget);
    await tester.tap(fab);
    await tester.pumpAndSettle();

    expect(find.text('New Staff Request'), findsOneWidget);

    await tester.enterText(
      find.widgetWithText(TextFormField, 'Title'),
      'Vacation request',
    );
    await tester.tap(find.widgetWithText(FilledButton, 'Submit'));
    await tester.pumpAndSettle();

    expect(fakeRepo.lastCreatedTitle, 'Vacation request');
    expect(fakeRepo.lastCreatedKind, StaffRequestKind.timeOff);
  });

  testWidgets('retrying a failed staff request reuses its request ID',
      (tester) async {
    final fakeRepo = _FakeStaffRequestsRepository([])
      ..createError = TimeoutException('Response lost');

    await tester.pumpWidget(
      ProviderScope(
        overrides: [
          activeVenueProvider.overrideWith((ref) => _testVenue),
          currentUserIdProvider.overrideWithValue('u1'),
          staffRequestsRepositoryProvider.overrideWithValue(fakeRepo),
        ],
        child: const MaterialApp(home: StaffRequestsScreen()),
      ),
    );
    await tester.pumpAndSettle();

    await tester.tap(find.byType(FloatingActionButton));
    await tester.pumpAndSettle();
    await tester.enterText(
      find.widgetWithText(TextFormField, 'Title'),
      'Vacation request',
    );
    await tester.tap(find.widgetWithText(FilledButton, 'Submit'));
    await tester.pumpAndSettle();
    // The dialog stays open with what was typed, so the retry is the same request.
    expect(find.text('New Staff Request'), findsOneWidget);
    fakeRepo.createError = null;
    await tester.tap(find.widgetWithText(FilledButton, 'Submit'));
    await tester.pumpAndSettle();

    expect(find.text('New Staff Request'), findsNothing);
    expect(fakeRepo.lastCreatedTitle, 'Vacation request');
    expect(fakeRepo.createRequestIds, hasLength(2));
    expect(fakeRepo.createRequestIds.first, isNotNull);
    expect(fakeRepo.createRequestIds.last, fakeRepo.createRequestIds.first);
  });

  testWidgets('cancelling a pending request calls repository', (tester) async {
    final fakeRepo = _FakeStaffRequestsRepository([
      _makeRequest(
        id: 'r1',
        title: 'Shift pickup',
        userId: 'u1',
      ),
    ]);

    await tester.pumpWidget(
      ProviderScope(
        overrides: [
          activeVenueProvider.overrideWith((ref) => _testVenue),
          currentUserIdProvider.overrideWithValue('u1'),
          staffRequestsRepositoryProvider.overrideWithValue(fakeRepo),
        ],
        child: const MaterialApp(home: StaffRequestsScreen()),
      ),
    );
    await tester.pumpAndSettle();

    final cancelBtn = find.widgetWithText(TextButton, 'Cancel');
    expect(cancelBtn, findsOneWidget);

    await tester.tap(cancelBtn);
    await tester.pumpAndSettle();

    expect(fakeRepo.lastCancelledId, 'r1');
  });

  testWidgets('a second tap while a cancel is being sent does nothing',
      (tester) async {
    final fakeRepo = _FakeStaffRequestsRepository([
      _makeRequest(id: 'r1', title: 'Day off'),
    ])
      ..cancelGate = Completer<void>();
    await tester.pumpWidget(
      ProviderScope(
        overrides: [
          activeVenueProvider.overrideWith((ref) => _testVenue),
          currentUserIdProvider.overrideWithValue('u1'),
          staffRequestsRepositoryProvider.overrideWithValue(fakeRepo),
        ],
        child: const MaterialApp(home: StaffRequestsScreen()),
      ),
    );
    await tester.pumpAndSettle();

    final cancel = find.widgetWithText(TextButton, 'Cancel');
    await tester.tap(cancel);
    await tester.pump();
    await tester.tap(cancel);
    await tester.pump();
    expect(fakeRepo.cancels, 1);

    fakeRepo.cancelGate!.complete();
    await tester.pumpAndSettle();
    await tester.tap(cancel);
    await tester.pumpAndSettle();
    expect(fakeRepo.cancels, 2, reason: 'and it can be tried again after');
  });

  testWidgets('approving a pending request calls repository', (tester) async {
    final fakeRepo = _FakeStaffRequestsRepository([
      _makeRequest(
        id: 'r1',
        title: 'Shift pickup',
        userId: 'u2',
      ),
    ]);

    await tester.pumpWidget(
      ProviderScope(
        overrides: [
          activeVenueProvider.overrideWith((ref) => _testVenue),
          currentUserIdProvider.overrideWithValue('u1'),
          canManageActiveVenueProvider.overrideWith((ref) async => true),
          staffRequestsRepositoryProvider.overrideWithValue(fakeRepo),
        ],
        child: const MaterialApp(home: StaffRequestsScreen()),
      ),
    );
    await tester.pumpAndSettle();

    final popupMenu = find.byType(PopupMenuButton<String>);
    expect(popupMenu, findsOneWidget);

    await tester.tap(popupMenu);
    await tester.pumpAndSettle();

    await tester.tap(find.text('Approve'));
    await tester.pumpAndSettle();

    expect(find.text('Approved Request'), findsOneWidget);

    await tester.tap(find.widgetWithText(FilledButton, 'Approved'));
    await tester.pumpAndSettle();

    expect(fakeRepo.lastReviewedId, 'r1');
    expect(fakeRepo.lastReviewedStatus, StaffRequestStatus.approved);
  });

  Future<void> pumpAs(
    WidgetTester tester,
    _FakeStaffRequestsRepository repo,
    String role,
  ) async {
    await tester.pumpWidget(
      ProviderScope(
        key: UniqueKey(),
        overrides: [
          activeVenueProvider.overrideWith((ref) => _testVenue),
          currentUserIdProvider.overrideWithValue('u1'),
          myVenueRoleProvider.overrideWith((ref) async => role),
          canManageActiveVenueProvider.overrideWith((ref) async => true),
          staffRequestsRepositoryProvider.overrideWithValue(repo),
        ],
        child: const MaterialApp(home: StaffRequestsScreen()),
      ),
    );
    await tester.pumpAndSettle();
  }

  testWidgets('an approval the schedule rejects says why', (tester) async {
    const reasons = {
      '23P01': 'already have a shift at this time',
      '40001': 'The shift changed since this request was made',
    };
    for (final MapEntry(key: code, value: reason) in reasons.entries) {
      final repo = _FakeStaffRequestsRepository([
        _makeRequest(id: 'r1', title: 'Shift pickup', userId: 'u2'),
      ])
        ..reviewError = PostgrestException(message: 'refused', code: code);
      await pumpAs(tester, repo, 'venue_manager');

      await tester.tap(find.byType(PopupMenuButton<String>));
      await tester.pumpAndSettle();
      await tester.tap(find.text('Approve'));
      await tester.pumpAndSettle();
      await tester.tap(find.widgetWithText(FilledButton, 'Approved'));
      await tester.pumpAndSettle();

      expect(find.textContaining(reason), findsOneWidget, reason: code);
    }
  });

  testWidgets('only an organization owner can review their own request',
      (tester) async {
    final repo = _FakeStaffRequestsRepository([
      _makeRequest(id: 'r1', title: 'My day off', userId: 'u1'),
    ]);
    for (final role in ['venue_manager', 'organization_admin']) {
      await pumpAs(tester, repo, role);
      expect(find.byType(PopupMenuButton<String>), findsNothing, reason: role);
      expect(find.widgetWithText(TextButton, 'Cancel'), findsOneWidget);
    }
    await pumpAs(tester, repo, 'organization_owner');
    expect(find.byType(PopupMenuButton<String>), findsOneWidget);
  });
}
