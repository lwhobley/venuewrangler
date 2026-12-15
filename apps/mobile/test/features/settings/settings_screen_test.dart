import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:supabase_flutter/supabase_flutter.dart';
import 'package:venuewrangler_mobile/core/auth/auth_providers.dart';
import 'package:venuewrangler_mobile/core/network/supabase_providers.dart';
import 'package:venuewrangler_mobile/features/invites/application/invites_providers.dart';
import 'package:venuewrangler_mobile/features/settings/application/settings_providers.dart';
import 'package:venuewrangler_mobile/features/settings/data/settings_repository.dart';
import 'package:venuewrangler_mobile/features/settings/domain/profile.dart';
import 'package:venuewrangler_mobile/features/settings/presentation/settings_screen.dart';
import 'package:venuewrangler_mobile/features/venues/application/venues_providers.dart';

class _FailingSettingsRepository implements SettingsRepository {
  _FailingSettingsRepository(this.error);

  final Object error;

  @override
  Future<void> updateDisplayName(String userId, String displayName) async =>
      throw error;

  @override
  dynamic noSuchMethod(Invocation invocation) => throw UnimplementedError();
}

void main() {
  // Signed out and never used for a request: the screen only reads its current user's email.
  final client = SupabaseClient(
    'https://settings.test',
    'public-test-key',
    httpClient: MockClient((request) async => http.Response('', 404)),
  );
  tearDownAll(client.dispose);

  testWidgets('a display-name save that fails offline is reported', (
    tester,
  ) async {
    await tester.pumpWidget(
      ProviderScope(
        overrides: [
          supabaseClientProvider.overrideWithValue(client),
          currentUserIdProvider.overrideWithValue('u1'),
          myProfileProvider
              .overrideWith((ref) async => const Profile(id: 'u1')),
          myVenueRoleProvider.overrideWith((ref) async => null),
          pendingInvitesProvider.overrideWith((ref) async => const []),
          settingsRepositoryProvider.overrideWithValue(
            // Not a PostgrestException: what a dropped connection throws.
            _FailingSettingsRepository(Exception('Failed host lookup')),
          ),
        ],
        child: const MaterialApp(home: SettingsScreen()),
      ),
    );
    await tester.pumpAndSettle();

    await tester.scrollUntilVisible(find.text('Set display name'), 200);
    await tester.tap(find.text('Set display name'));
    await tester.pumpAndSettle();
    await tester.enterText(find.byType(TextField), 'Sam');
    await tester.tap(find.text('Save'));
    await tester.pumpAndSettle();

    expect(tester.takeException(), isNull);
    expect(
      find.text('Something went wrong. Please try again.'),
      findsOneWidget,
    );
  });
}
