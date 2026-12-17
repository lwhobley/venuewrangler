import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:image_picker/image_picker.dart';
import 'package:venuewrangler_mobile/core/auth/auth_providers.dart';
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
}
