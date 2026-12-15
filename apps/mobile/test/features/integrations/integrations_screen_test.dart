import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:venuewrangler_mobile/features/integrations/application/integrations_providers.dart';
import 'package:venuewrangler_mobile/features/integrations/domain/payroll_connection.dart';
import 'package:venuewrangler_mobile/features/integrations/presentation/integrations_screen.dart';
import 'package:venuewrangler_mobile/features/venues/application/venues_providers.dart';
import 'package:venuewrangler_mobile/features/venues/domain/venue.dart';

void main() {
  testWidgets(
      'a connection stays connected after its access-token expiry passes; '
      'status and last_error decide a reconnect', (tester) async {
    await tester.pumpWidget(
      ProviderScope(
        overrides: [
          activeVenueProvider.overrideWith(
            (ref) => Venue(
              id: 'venue-1',
              organizationId: 'org-1',
              name: 'The Lounge',
              createdAt: DateTime(2026),
            ),
          ),
          payrollConnectionsForVenueProvider('venue-1').overrideWith(
            (ref) async => [
              // token_expires_at is the hour-long access token written at connect time.
              PayrollConnection(
                venueId: 'venue-1',
                provider: 'quickbooks',
                status: 'connected',
                externalAccountId: 'realm-1',
                tokenExpiresAt:
                    DateTime.now().subtract(const Duration(hours: 2)),
              ),
              const PayrollConnection(
                venueId: 'venue-1',
                provider: 'gusto',
                status: 'error',
                lastError: 'Gusto access was revoked.',
              ),
            ],
          ),
        ],
        child: const MaterialApp(home: IntegrationsScreen()),
      ),
    );
    await tester.pumpAndSettle();

    expect(find.text('Connected (realm-1)'), findsOneWidget);
    expect(find.text('Authorization expired'), findsNothing);
    expect(find.text('Reconnect'), findsNothing);
    expect(find.widgetWithText(OutlinedButton, 'Disconnect'), findsOneWidget);
    // Gusto (error) and Square (never connected) offer Connect.
    expect(find.text('Gusto access was revoked.'), findsOneWidget);
    expect(find.widgetWithText(FilledButton, 'Connect'), findsNWidgets(2));
  });
}
