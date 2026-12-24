import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:image_picker/image_picker.dart';
import 'package:venuewrangler_mobile/core/auth/auth_providers.dart';
import 'package:venuewrangler_mobile/core/errors/app_error.dart';
import 'package:venuewrangler_mobile/core/theme/app_theme.dart';
import 'package:venuewrangler_mobile/features/media/application/image_picker_service.dart';
import 'package:venuewrangler_mobile/features/venues/application/venues_providers.dart';
import 'package:venuewrangler_mobile/features/venues/domain/venue.dart';
import 'package:venuewrangler_mobile/features/workforce/application/employee_profiles_providers.dart';
import 'package:venuewrangler_mobile/features/workforce/application/workforce_providers.dart';
import 'package:venuewrangler_mobile/features/workforce/data/employee_profiles_repository.dart';
import 'package:venuewrangler_mobile/features/workforce/data/workforce_repository.dart';
import 'package:venuewrangler_mobile/features/workforce/domain/employee_hr_profile.dart';
import 'package:venuewrangler_mobile/features/workforce/domain/workforce_models.dart';
import 'package:venuewrangler_mobile/features/workforce/presentation/employee_profile_widgets.dart';
import 'package:venuewrangler_mobile/features/workforce/presentation/workforce_roster_screen.dart';

import '../mfa/fake_mfa_repository.dart';

class _MfaGatedWorkforce extends _Workforce {
  @override
  Future<void> createInvite({
    required String venueId,
    required String email,
    required WorkforceRole role,
  }) async =>
      throw const MfaRequiredError();
}

class _Workforce implements WorkforceRepository {
  _Workforce([this.roster = const []]);

  final List<RosterMember> roster;

  @override
  Future<List<RosterMember>> fetchRosterForVenue(String venueId) async =>
      roster;

  @override
  Future<List<Invite>> fetchInvitesForVenue(String venueId) async => [
        Invite(
          id: 'invite-1',
          venueId: venueId,
          email: 'new@example.com',
          role: WorkforceRole.staff,
          status: InviteStatus.pending,
          createdAt: DateTime(2026),
        ),
      ];

  @override
  // Not a PostgrestException: what a dropped connection throws.
  Future<void> revokeInvite(String inviteId) async =>
      throw Exception('Failed host lookup');

  @override
  dynamic noSuchMethod(Invocation invocation) => throw UnimplementedError();
}

class _PinWorkforce extends _Workforce {
  _PinWorkforce()
      : super(const [
          RosterMember(
            userId: 'server',
            role: 'staff',
            displayName: 'Sam Server',
          ),
        ]);

  bool offline = true;
  int resets = 0;

  @override
  Future<List<StaffPinStatus>> fetchStaffPinStatus(String venueId) async =>
      offline
          ? throw Exception('Failed host lookup')
          : const [
              StaffPinStatus(
                userId: 'server',
                hasPin: true,
                isLocked: false,
                isEligible: true,
              ),
            ];

  @override
  Future<String> resetStaffLoginPin({
    required String venueId,
    required String userId,
  }) async {
    resets++;
    return '1234';
  }
}

/// Counts photo loads: the roster must make one for the venue, not one per person.
class _Profiles implements EmployeeProfilesRepository {
  _Profiles([this.photos = const {}]);

  Map<String, StaffPhoto> photos;
  int venuePhotoLoads = 0;
  int personPhotoLoads = 0;

  @override
  Future<Map<String, StaffPhoto>> fetchVenuePhotos(String venueId) async {
    venuePhotoLoads++;
    return photos;
  }

  @override
  Future<StaffPhoto?> fetchPhoto(StaffProfileKey key) async {
    personPhotoLoads++;
    return photos[key.userId];
  }

  @override
  Future<void> uploadPhoto(
    StaffProfileKey key,
    String organizationId,
    String filePath,
  ) async {
    photos = {...photos, key.userId: _photo(key.userId)};
  }

  @override
  Future<EmployeeHrProfile> fetchHr(StaffProfileKey key) async =>
      EmployeeHrProfile({});

  @override
  dynamic noSuchMethod(Invocation invocation) => throw UnimplementedError();
}

class _ImagePicker implements ImagePickerService {
  @override
  Future<String?> pickImage({required ImageSource source}) async => 'photo.jpg';
}

StaffPhoto _photo(String userId) =>
    StaffPhoto(url: 'https://photos.test/$userId?token=t', revision: '1');

Future<void> _pumpRoster(
  WidgetTester tester, {
  required int people,
  required _Profiles profiles,
}) async {
  await tester.pumpWidget(
    ProviderScope(
      overrides: [
        activeVenueProvider.overrideWith(
          (ref) => Venue(
            id: 'venue-1',
            organizationId: 'org',
            name: 'Venue',
            createdAt: DateTime(2026),
          ),
        ),
        currentUserIdProvider.overrideWithValue('boss'),
        myVenueRoleProvider.overrideWith((ref) async => 'venue_manager'),
        workforceRepositoryProvider.overrideWithValue(
          _Workforce([
            for (var i = 0; i < people; i++)
              RosterMember(
                userId: 'user-$i',
                role: 'staff',
                displayName: 'Person $i',
              ),
          ]),
        ),
        employeeProfilesRepositoryProvider.overrideWithValue(profiles),
        imagePickerServiceProvider.overrideWithValue(_ImagePicker()),
      ],
      child: MaterialApp(
        theme: AppTheme.light(),
        home: const WorkforceRosterScreen(),
      ),
    ),
  );
  await tester.pumpAndSettle();
}

void main() {
  testWidgets('a roster of many people loads their photos in one batch',
      (tester) async {
    const people = 12;
    final profiles = _Profiles({
      'user-0': _photo('user-0'),
      'user-1': _photo('user-1'),
    });

    await _pumpRoster(tester, people: people, profiles: profiles);

    expect(find.byType(StaffAvatar), findsNWidgets(people));
    expect(profiles.venuePhotoLoads, 1);
    expect(profiles.personPhotoLoads, 0);
    // The two people with a photo get it from the batch; everyone else shows initials.
    expect(find.byType(Image), findsNWidgets(2));
    expect(find.text('P5'), findsOneWidget);
    expect(tester.takeException(), isNull);
  });

  testWidgets('a photo uploaded from the roster refreshes the batch once',
      (tester) async {
    final profiles = _Profiles();
    await _pumpRoster(tester, people: 3, profiles: profiles);
    expect(find.byType(Image), findsNothing);

    await tester.tap(find.text('Person 0'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('Add or change photo'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('Choose from photos'));
    await tester.pumpAndSettle();

    expect(find.text('Profile photo updated.'), findsOneWidget);
    expect(profiles.venuePhotoLoads, 2);
    expect(profiles.personPhotoLoads, 0);
    // Both the roster tile and the open profile sheet now show the new photo.
    expect(find.byType(Image), findsNWidgets(2));
    expect(tester.takeException(), isNull);
  });

  testWidgets('an invite revoke that fails offline is reported',
      (tester) async {
    await tester.pumpWidget(
      ProviderScope(
        overrides: [
          activeVenueProvider.overrideWith(
            (ref) => Venue(
              id: 'venue-1',
              organizationId: 'org',
              name: 'Venue',
              createdAt: DateTime(2026),
            ),
          ),
          currentUserIdProvider.overrideWithValue('boss'),
          myVenueRoleProvider.overrideWith((ref) async => 'venue_manager'),
          workforceRepositoryProvider.overrideWithValue(_Workforce()),
        ],
        child: MaterialApp(
          theme: AppTheme.light(),
          home: const WorkforceRosterScreen(),
        ),
      ),
    );
    await tester.pumpAndSettle();

    await tester.tap(find.text('Revoke'));
    await tester.pumpAndSettle();

    expect(tester.takeException(), isNull);
    expect(
      find.text('Could not revoke the invite. Please try again.'),
      findsOneWidget,
    );
  });

  final venue = Venue(
    id: 'venue-1',
    organizationId: 'org',
    name: 'Venue',
    createdAt: DateTime(2026),
  );

  testWidgets('an admin gets no HR or PIN actions the server would refuse',
      (tester) async {
    tester.view.physicalSize = const Size(900, 3000);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);

    Future<void> open(String actorRole, String name) async {
      await tester.pumpWidget(
        ProviderScope(
          key: UniqueKey(),
          overrides: [
            activeVenueProvider.overrideWith((ref) => venue),
            currentUserIdProvider.overrideWithValue('boss'),
            myVenueRoleProvider.overrideWith((ref) async => actorRole),
            workforceRepositoryProvider.overrideWithValue(
              _Workforce(const [
                RosterMember(
                  userId: 'peer',
                  role: 'organization_admin',
                  displayName: 'Peer Admin',
                ),
                RosterMember(
                  userId: 'server',
                  role: 'staff',
                  displayName: 'Sam Server',
                ),
              ]),
            ),
            employeeProfilesRepositoryProvider.overrideWithValue(_Profiles()),
          ],
          child: MaterialApp(
            theme: AppTheme.light(),
            home: const WorkforceRosterScreen(),
          ),
        ),
      );
      await tester.pumpAndSettle();
      await tester.tap(find.text(name));
      await tester.pumpAndSettle();
    }

    await open('organization_admin', 'Peer Admin');
    expect(find.byType(EmployeeHrCard), findsNothing);

    await open('organization_admin', 'Sam Server');
    expect(find.byType(EmployeeHrCard), findsOneWidget);
    expect(find.text('Staff Login PIN'), findsOneWidget);

    // An owner may edit an admin's details, but organization admins have no PIN.
    await open('organization_owner', 'Peer Admin');
    expect(find.byType(EmployeeHrCard), findsOneWidget);
    expect(find.text('Staff Login PIN'), findsNothing);
  });

  testWidgets('an invite that needs two-factor offers to set it up',
      (tester) async {
    await tester.pumpWidget(
      ProviderScope(
        overrides: [
          activeVenueProvider.overrideWith((ref) => venue),
          currentUserIdProvider.overrideWithValue('boss'),
          myVenueRoleProvider.overrideWith((ref) async => 'venue_manager'),
          canManageActiveVenueProvider.overrideWith((ref) async => true),
          workforceRepositoryProvider.overrideWithValue(_MfaGatedWorkforce()),
          mfaRepositoryProvider.overrideWithValue(FakeMfaRepository()),
        ],
        child: MaterialApp(
          theme: AppTheme.light(),
          home: const WorkforceRosterScreen(),
        ),
      ),
    );
    await tester.pumpAndSettle();
    await tester.tap(find.text('Add New Staff'));
    await tester.pumpAndSettle();
    await tester.enterText(find.byType(TextField), 'new@example.com');
    await tester.tap(find.widgetWithText(FilledButton, 'Invite'));
    // The Invite button spins behind the dialog, so this never settles.
    await tester.pump();
    await tester.pump(const Duration(seconds: 1));

    expect(find.text('Two-factor authentication required'), findsOneWidget);
    expect(find.text('Set up'), findsOneWidget);
    await tester.tap(find.text('Not now'));
    await tester.pumpAndSettle();
    expect(
      find.textContaining('Set up an authenticator app in'),
      findsOneWidget,
    );
  });

  testWidgets('a PIN is not issued until the current one is known',
      (tester) async {
    tester.view.physicalSize = const Size(900, 3000);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);
    final workforce = _PinWorkforce();
    await tester.pumpWidget(
      ProviderScope(
        overrides: [
          activeVenueProvider.overrideWith((ref) => venue),
          currentUserIdProvider.overrideWithValue('boss'),
          myVenueRoleProvider.overrideWith((ref) async => 'venue_manager'),
          workforceRepositoryProvider.overrideWithValue(workforce),
          employeeProfilesRepositoryProvider.overrideWithValue(_Profiles()),
        ],
        child: MaterialApp(
          theme: AppTheme.light(),
          home: const WorkforceRosterScreen(),
        ),
      ),
    );
    await tester.pumpAndSettle();
    await tester.tap(find.text('Sam Server'));
    await tester.pumpAndSettle();
    expect(find.text('Could not check their PIN'), findsOneWidget);
    expect(find.text('Issue 4-digit PIN'), findsNothing);

    workforce.offline = false;
    await tester.tap(find.text('Try again'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('Reset 4-digit PIN'));
    await tester.pumpAndSettle();
    expect(find.text('Reset login PIN?'), findsOneWidget);
    expect(workforce.resets, 0);
  });
}
