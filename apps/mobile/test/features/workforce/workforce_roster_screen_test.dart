import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:venuewrangler_mobile/core/auth/auth_providers.dart';
import 'package:venuewrangler_mobile/core/theme/app_theme.dart';
import 'package:venuewrangler_mobile/features/venues/application/venues_providers.dart';
import 'package:venuewrangler_mobile/features/venues/domain/venue.dart';
import 'package:venuewrangler_mobile/features/workforce/application/workforce_providers.dart';
import 'package:venuewrangler_mobile/features/workforce/data/workforce_repository.dart';
import 'package:venuewrangler_mobile/features/workforce/domain/workforce_models.dart';
import 'package:venuewrangler_mobile/features/workforce/presentation/workforce_roster_screen.dart';

class _Workforce implements WorkforceRepository {
  @override
  Future<List<RosterMember>> fetchRosterForVenue(String venueId) async =>
      const [];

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

void main() {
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
