import 'dart:typed_data';

import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' show ClientException;
import 'package:venuewrangler_mobile/core/auth/auth_providers.dart';
import 'package:venuewrangler_mobile/core/errors/app_error.dart';
import 'package:venuewrangler_mobile/core/theme/app_theme.dart';
import 'package:venuewrangler_mobile/features/documents/application/document_picker_service.dart';
import 'package:venuewrangler_mobile/features/documents/application/documents_providers.dart';
import 'package:venuewrangler_mobile/features/documents/data/documents_repository.dart';
import 'package:venuewrangler_mobile/features/documents/domain/venue_document.dart';
import 'package:venuewrangler_mobile/features/documents/presentation/documents_screen.dart';
import 'package:venuewrangler_mobile/features/venues/application/venues_providers.dart';
import 'package:venuewrangler_mobile/features/venues/domain/venue.dart';

class _Picker extends Fake implements DocumentPickerService {
  @override
  Future<PickedDocument?> pickDocument() async =>
      PickedDocument(name: 'menu.pdf', bytes: Uint8List(1));
}

class _Documents implements DocumentsRepository {
  final uploads = <({String? id, String category})>[];

  @override
  Future<String> uploadDocument({
    String? requestId,
    required String venueId,
    required String title,
    required String category,
    required String fileName,
    String? localFilePath,
    Uint8List? bytes,
  }) async {
    uploads.add((id: requestId, category: category));
    throw const NetworkError();
  }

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
  Future<_Documents> pump(WidgetTester tester) async {
    final documents = _Documents();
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
          documentsRepositoryProvider.overrideWithValue(documents),
          documentPickerServiceProvider.overrideWithValue(_Picker()),
          canManageActiveVenueProvider.overrideWith((ref) async => true),
        ],
        child: MaterialApp(
          theme: AppTheme.light(),
          home: const DocumentsScreen(),
        ),
      ),
    );
    await tester.pumpAndSettle();
    return documents;
  }

  testWidgets('an upload retry reuses its id unless the details changed',
      (tester) async {
    final documents = await pump(tester);
    await tester.tap(find.byType(FloatingActionButton));
    await tester.pumpAndSettle();
    final upload = find.widgetWithText(FilledButton, 'Upload');
    await tester.tap(upload);
    await tester.pumpAndSettle();
    await tester.tap(upload);
    await tester.pumpAndSettle();
    await tester.tap(find.text('SOP').last);
    await tester.pumpAndSettle();
    await tester.tap(find.text('Form').last);
    await tester.pumpAndSettle();
    await tester.tap(upload);
    await tester.pumpAndSettle();

    final ids = documents.uploads.map((u) => u.id).toList();
    expect(ids, hasLength(3));
    expect(ids.first, isNotNull);
    expect(ids[1], ids[0]);
    expect(ids[2], isNot(ids[0]));
    expect(documents.uploads.last.category, 'form');
  });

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
