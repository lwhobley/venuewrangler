import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' show ClientException;
import 'package:venuewrangler_mobile/core/auth/auth_providers.dart';
import 'package:venuewrangler_mobile/core/theme/app_theme.dart';
import 'package:venuewrangler_mobile/features/documents/application/documents_providers.dart';
import 'package:venuewrangler_mobile/features/documents/data/documents_repository.dart';
import 'package:venuewrangler_mobile/features/documents/domain/venue_document.dart';
import 'package:venuewrangler_mobile/features/documents/presentation/documents_screen.dart';
import 'package:venuewrangler_mobile/features/venues/application/venues_providers.dart';
import 'package:venuewrangler_mobile/features/venues/domain/venue.dart';

class _Documents implements DocumentsRepository {
  @override
  Future<List<VenueDocument>> getDocuments({required String venueId}) async => [
        VenueDocument(
          id: 'doc-1',
          title: 'Opening checklist',
          fileName: 'opening.pdf',
          category: 'sop',
          mimeType: 'application/pdf',
          sizeBytes: 1024,
          storagePath: 'org/venue-1/opening.pdf',
          createdAt: DateTime(2026),
        ),
      ];

  @override
  // Not a StorageException: what a dropped connection throws.
  Future<String> getSignedUrl({required String storagePath}) async =>
      throw Exception('Failed host lookup');

  @override
  Future<void> deleteDocument({required String documentId}) async =>
      throw ClientException('Failed host lookup');

  @override
  dynamic noSuchMethod(Invocation invocation) => throw UnimplementedError();
}

void main() {
  Future<void> pump(WidgetTester tester) async {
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
          currentUserIdProvider.overrideWithValue('u1'),
          documentsRepositoryProvider.overrideWithValue(_Documents()),
        ],
        child: MaterialApp(
          theme: AppTheme.light(),
          home: const DocumentsScreen(),
        ),
      ),
    );
    await tester.pumpAndSettle();
  }

  testWidgets('deleting a document that fails offline is reported',
      (tester) async {
    await pump(tester);

    await tester.tap(find.byTooltip('Delete'));
    await tester.pumpAndSettle();
    await tester.tap(find.widgetWithText(FilledButton, 'Delete'));
    await tester.pumpAndSettle();

    expect(tester.takeException(), isNull);
    expect(
      find.text(
        'Could not delete the document. Check your connection and try again.',
      ),
      findsOneWidget,
    );
    expect(find.text('Opening checklist'), findsOneWidget);
  });

  testWidgets('opening a document that fails offline is reported',
      (tester) async {
    await pump(tester);

    await tester.tap(find.text('Opening checklist'));
    await tester.pumpAndSettle();

    expect(tester.takeException(), isNull);
    expect(
      find.text('Could not open the document. Please try again.'),
      findsOneWidget,
    );
  });
}
