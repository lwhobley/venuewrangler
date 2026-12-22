import 'dart:typed_data';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:venuewrangler_mobile/core/auth/auth_providers.dart';
import 'package:venuewrangler_mobile/core/theme/app_theme.dart';
import 'package:venuewrangler_mobile/features/venues/application/venues_providers.dart';
import 'package:venuewrangler_mobile/features/venues/domain/venue.dart';
import 'package:venuewrangler_mobile/features/workforce/application/employee_profiles_providers.dart';
import 'package:venuewrangler_mobile/features/workforce/data/employee_profiles_repository.dart';
import 'package:venuewrangler_mobile/features/workforce/domain/employee_hr_profile.dart';
import 'package:venuewrangler_mobile/features/workforce/presentation/employee_profile_widgets.dart';

class _Profiles implements EmployeeProfilesRepository {
  Map<String, dynamic>? saved;
  StaffProfileKey? savedKey;
  @override
  Future<EmployeeHrProfile> fetchHr(StaffProfileKey key) async =>
      EmployeeHrProfile({'phone': '555-0100', 'hourly_rate_cents': 2500});
  @override
  Future<void> saveHr(StaffProfileKey key, Map<String, dynamic> fields) async {
    saved = fields;
    savedKey = key;
  }

  @override
  Future<StaffPhoto?> fetchPhoto(StaffProfileKey key) async => null;
  @override
  Future<Map<String, StaffPhoto>> fetchVenuePhotos(String venueId) async =>
      const {};
  @override
  Future<void> uploadPhoto(
    StaffProfileKey key,
    String organizationId,
    String filePath,
  ) async {}
}

const _key = (venueId: 'venue-1', userId: 'user-1');
Venue _venue(String id) => Venue(
      id: id,
      organizationId: 'org-1',
      name: 'Venue',
      createdAt: DateTime(2026),
    );

void main() {
  test(
      'clears blank contact fields and excludes protected employment fields from self edits',
      () {
    final payload = hrUpdatePayload(
      {
        'phone': ' ',
        'address': '',
        'hourly_rate_cents': '9999',
        'pto_hours': '500',
      },
      manageEmployment: false,
    );
    expect(payload, {'phone': null, 'address': null});
  });
  test(
      'manager payroll values use cents, permit clears, and normalize certifications',
      () {
    expect(
        hrUpdatePayload(
          {
            'hourly_rate_cents': '24.75',
            'certifications': 'Food safety, Food safety, First aid',
            'pto_hours': '8.5',
          },
          manageEmployment: true,
        ),
        {
          'hourly_rate_cents': 2475,
          'certifications': ['Food safety', 'First aid'],
          'pto_hours': 8.5,
        });
    expect(
      hrUpdatePayload(
        {'hourly_rate_cents': ''},
        manageEmployment: true,
      )['hourly_rate_cents'],
      isNull,
    );
    expect(
      () => hrUpdatePayload({'pto_hours': 'NaN'}, manageEmployment: true),
      throwsFormatException,
    );
    expect(hrFieldProblem('date_of_birth', '2026-02-31'), isNotNull);
  });
  test('job roles are a manager-only list, deduplicated ignoring case', () {
    expect(
      hrUpdatePayload(
        {'job_roles': 'Server, bartender , Server, , Bartender'},
        manageEmployment: true,
      ),
      {
        'job_roles': ['Server', 'bartender'],
      },
    );
    expect(
      hrUpdatePayload({'job_roles': 'Server'}, manageEmployment: false),
      isEmpty,
    );
    expect(
      hrUpdatePayload({'job_roles': ''}, manageEmployment: true),
      {'job_roles': <String>[]},
    );
    final elevenRoles = List.generate(11, (i) => 'Role $i').join(', ');
    expect(hrFieldProblem('job_roles', elevenRoles), isNotNull);
    expect(hrFieldProblem('job_roles', 'R' * 61), isNotNull);
    final profile = EmployeeHrProfile({
      'job_roles': ['Server', 'Bartender'],
    });
    expect(profile.jobRoles, ['Server', 'Bartender']);
    expect(profile.fieldText('job_roles'), 'Server, Bartender');
  });
  test('manager cannot edit peer manager employment details', () {
    bool can(String actor, String target) =>
        canManageEmployeeDetails(actor, target, isSelf: false);
    expect(can('venue_manager', 'venue_manager'), isFalse);
    expect(can('venue_manager', 'staff'), isTrue);
    expect(can('organization_owner', 'venue_manager'), isTrue);
    expect(can('staff', 'staff'), isFalse);
  });
  test('organization admin rights match can_manage_staff_profile', () {
    bool can(String actor, String target, {bool isSelf = false}) =>
        canManageEmployeeDetails(actor, target, isSelf: isSelf);
    expect(can('organization_admin', 'staff'), isTrue);
    expect(can('organization_admin', 'venue_manager'), isTrue);
    expect(can('organization_admin', 'organization_admin'), isFalse);
    expect(can('organization_admin', 'organization_owner'), isFalse);
    expect(
      can('organization_admin', 'organization_admin', isSelf: true),
      isFalse,
    );
    expect(
      can('organization_owner', 'organization_owner', isSelf: true),
      isTrue,
    );
  });
  test('photo bytes reject unsupported types and files above 5 MB', () {
    expect(
      profileImageMime(Uint8List.fromList([255, 216, 255, 0])),
      'image/jpeg',
    );
    expect(
      () => profileImageMime(Uint8List.fromList('a file.jpg'.codeUnits)),
      throwsFormatException,
    );
    expect(
      () => profileImageMime(Uint8List(5 * 1024 * 1024 + 1)),
      throwsFormatException,
    );
  });
  testWidgets(
      'personal editor saves an explicit field clear without changing payroll',
      (tester) async {
    final repo = _Profiles();
    await tester.pumpWidget(
      ProviderScope(
        overrides: [
          currentUserIdProvider.overrideWithValue('user-1'),
          activeVenueProvider.overrideWith((ref) => _venue('venue-1')),
          employeeProfilesRepositoryProvider.overrideWithValue(repo),
        ],
        child: MaterialApp(
          theme: AppTheme.light(),
          home: const Scaffold(
            body: SingleChildScrollView(
              child: EmployeeHrCard(
                profileKey: _key,
                name: 'Alex',
                manageEmployment: false,
              ),
            ),
          ),
        ),
      ),
    );
    await tester.pumpAndSettle();
    await tester.tap(find.text('Edit my details'));
    await tester.pumpAndSettle();
    final phone = find.widgetWithText(TextFormField, 'Phone');
    await tester.ensureVisible(phone);
    await tester.enterText(phone, '');
    await tester.tap(find.text('Save details'));
    await tester.pumpAndSettle();
    expect(repo.savedKey, _key);
    expect(repo.saved!['phone'], isNull);
    expect(repo.saved!.containsKey('hourly_rate_cents'), isFalse);
    expect(tester.takeException(), isNull);
  });
  testWidgets('a manager edit sends only the changed field, never the wage',
      (tester) async {
    tester.view.physicalSize = const Size(800, 3000);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);
    final repo = _Profiles();
    await tester.pumpWidget(
      ProviderScope(
        overrides: [
          currentUserIdProvider.overrideWithValue('boss'),
          activeVenueProvider.overrideWith((ref) => _venue('venue-1')),
          employeeProfilesRepositoryProvider.overrideWithValue(repo),
        ],
        child: MaterialApp(
          theme: AppTheme.light(),
          home: const Scaffold(
            body: SingleChildScrollView(
              child: EmployeeHrCard(
                profileKey: _key,
                name: 'Alex',
                manageEmployment: true,
              ),
            ),
          ),
        ),
      ),
    );
    await tester.pumpAndSettle();
    await tester.tap(find.text('Edit employee profile'));
    await tester.pumpAndSettle();
    final phone = find.widgetWithText(TextFormField, 'Phone');
    await tester.ensureVisible(phone);
    await tester.enterText(phone, '555-0199');
    await tester.tap(find.text('Save details'));
    await tester.pumpAndSettle();
    expect(repo.saved, {'phone': '555-0199'});
    expect(tester.takeException(), isNull);
  });
  testWidgets('an open editor refuses a save after venue switching',
      (tester) async {
    final repo = _Profiles();
    final container = ProviderContainer(
      overrides: [
        currentUserIdProvider.overrideWithValue('user-1'),
        activeVenueProvider.overrideWith((ref) => _venue('venue-1')),
        employeeProfilesRepositoryProvider.overrideWithValue(repo),
      ],
    );
    addTearDown(container.dispose);
    await tester.pumpWidget(
      UncontrolledProviderScope(
        container: container,
        child: MaterialApp(
          theme: AppTheme.light(),
          home: const Scaffold(
            body: SingleChildScrollView(
              child: EmployeeHrCard(
                profileKey: _key,
                name: 'Alex',
                manageEmployment: false,
              ),
            ),
          ),
        ),
      ),
    );
    await tester.pumpAndSettle();
    await tester.tap(find.text('Edit my details'));
    await tester.pumpAndSettle();
    container.read(activeVenueProvider.notifier).state = _venue('venue-2');
    await tester.tap(find.text('Save details'));
    await tester.pumpAndSettle();
    expect(repo.saved, isNull);
    expect(tester.takeException(), isNull);
  });
}
