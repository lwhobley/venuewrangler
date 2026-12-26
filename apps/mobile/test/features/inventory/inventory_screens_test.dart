import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:supabase_flutter/supabase_flutter.dart' show PostgrestException;
import 'package:venuewrangler_mobile/core/auth/auth_providers.dart';
import 'package:venuewrangler_mobile/core/theme/app_theme.dart';
import 'package:venuewrangler_mobile/features/venues/application/venues_providers.dart';
import 'package:venuewrangler_mobile/features/venues/domain/venue.dart';
import 'package:venuewrangler_mobile/features/inventory/application/inventory_providers.dart';
import 'package:venuewrangler_mobile/features/inventory/data/inventory_repository.dart';
import 'package:venuewrangler_mobile/features/inventory/domain/inventory_item.dart';
import 'package:venuewrangler_mobile/features/inventory/domain/inventory_v2.dart';
import 'package:venuewrangler_mobile/features/inventory/presentation/inventory_action_sheet.dart';
import 'package:venuewrangler_mobile/features/inventory/presentation/inventory_list_screen.dart';
import 'package:venuewrangler_mobile/features/inventory/presentation/inventory_count_screen.dart';
import 'package:venuewrangler_mobile/features/inventory/presentation/inventory_import_screen.dart';
import 'package:venuewrangler_mobile/features/inventory/presentation/inventory_widgets.dart';
import 'package:venuewrangler_mobile/features/ai/application/ai_providers.dart';
import 'package:venuewrangler_mobile/features/ai/data/ai_repository.dart';
import 'package:venuewrangler_mobile/features/ai/domain/ai_models.dart';

const scope = (venueId: 'venue', organizationId: 'org');
final count = InventoryCount.fromJson({
  'id': 'count',
  'status': 'in_progress',
  'count_type': 'partial',
  'started_at': '2026-10-07T12:00:00Z',
});
final snapshot = InventorySnapshot(
  items: [
    InventoryItem(
      id: 'vodka',
      venueId: 'venue',
      name: 'Tito’s Vodka',
      unitCostUsd: 24.50,
      updatedAt: DateTime(2026),
      categoryId: 'liquor',
      countUnit: 'Bottle',
    ),
  ],
  categories: [
    InventoryCategory.fromJson(
      {'id': 'liquor', 'name': 'Liquor', 'inventory_group': 'Beverage'},
    ),
  ],
  subcategories: [],
  areas: [
    InventoryArea.fromJson({'id': 'bar', 'name': 'Main Bar'}),
  ],
  subAreas: [],
  stock: [
    InventoryStock.fromJson({
      'id': 'stock',
      'inventory_item_id': 'vodka',
      'area_id': 'bar',
      'quantity': 3.5,
      'par_level': 8,
    }),
  ],
  counts: [count],
  history: [],
  outstandingCountRows: 2,
);

class InventoryTestRepository extends Fake implements InventoryRepository {
  List<Map<String, dynamic>>? saved;
  bool completed = false, cancelled = false;
  @override
  Future<InventorySnapshot> fetchSnapshot(
    String venueId,
    String organizationId,
  ) async =>
      snapshot;
  @override
  Future<List<InventoryItem>> fetchItemsForVenue(String venueId) async =>
      snapshot.items;
  @override
  Future<List<InventoryCountLine>> fetchCountLines(String countId) async => [
        InventoryCountLine.fromJson({
          'id': 'line1',
          'item_name': 'Tito’s Vodka',
          'location_name': 'Main Bar',
          'count_unit': 'Bottle',
          'previous_quantity': 6.5,
          'unit_cost_snapshot': 24.5,
          'counted_quantity': completed ? 4.5 : null,
          'variance_quantity': completed ? -2 : null,
          'variance_value': completed ? -49 : null,
        }),
        InventoryCountLine.fromJson({
          'id': 'line2',
          'item_name': 'Chicken Breast',
          'location_name': 'Kitchen',
          'count_unit': 'Pound',
          'previous_quantity': 14.25,
          'unit_cost_snapshot': 3.2,
        }),
      ];
  @override
  Future<void> saveCount(
    String countId,
    List<Map<String, dynamic>> values, {
    bool complete = false,
    bool cancel = false,
  }) async {
    saved = values;
    completed = complete;
    cancelled = cancel;
  }
}

class InventoryTestAi extends Fake implements AiRepository {
  @override
  Future<InventoryParseResult> parseInventory({
    required String venueId,
    required String pastedText,
  }) async {
    expect(venueId, 'venue');
    return const InventoryParseResult([
      InventoryLineItem(
        name: 'Tito’s Vodka',
        quantity: 12,
        unit: 'Bottle',
        unitCostUsd: 24.5,
        sizeAmount: 1,
        sizeUnit: 'L',
      ),
    ]);
  }
}

class ImportTestRepository extends InventoryTestRepository {
  final operationIds = <String>[];
  Future<void> Function()? result;

  @override
  Future<void> applyAction(
    String stockId,
    String action,
    String quantity, {
    required String operationId,
    String? destinationId,
    String? reason,
    String? notes,
  }) async {
    operationIds.add(operationId);
    await result?.call();
  }
}

/// Keeps saved counts the way the server does, so a test can act as a second device by
/// changing [counted] or [status] behind the screen's back.
class CountingRepository extends InventoryTestRepository {
  final versions = <String, int>{};
  final counted = <String, double?>{'line1': null, 'line2': null};
  final saves = <List<Map<String, dynamic>>>[];
  String status = 'in_progress';
  Object? saveError;

  /// Saves the next values and then fails, as when the connection drops before the answer.
  bool loseReply = false;

  @override
  Future<InventorySnapshot> fetchSnapshot(
    String venueId,
    String organizationId,
  ) async =>
      InventorySnapshot(
        items: snapshot.items,
        categories: snapshot.categories,
        subcategories: snapshot.subcategories,
        areas: snapshot.areas,
        subAreas: snapshot.subAreas,
        stock: snapshot.stock,
        counts: [
          InventoryCount.fromJson({
            'id': 'count',
            'status': status,
            'count_type': 'partial',
            'started_at': '2026-10-07T12:00:00Z',
          }),
        ],
        history: const [],
      );

  @override
  Future<List<InventoryCountLine>> fetchCountLines(String countId) async => [
        for (final line in counted.entries)
          InventoryCountLine.fromJson({
            'id': line.key,
            'item_name': line.key,
            'location_name': 'Main Bar',
            'count_unit': 'Bottle',
            'counted_quantity': line.value,
            'edit_revision': versions[line.key] ?? 0,
          }),
      ];

  @override
  Future<void> saveCount(
    String countId,
    List<Map<String, dynamic>> values, {
    bool complete = false,
    bool cancel = false,
  }) async {
    if (saveError != null) throw saveError!;
    for (final value in values) {
      if (value['edit_revision'] != (versions[value['id']] ?? 0)) {
        throw const PostgrestException(message: 'stale', code: 'PT409');
      }
    }
    saves.add(values);
    for (final value in values) {
      final quantity = value['quantity'] as String?;
      versions[value['id'] as String] = (value['edit_revision'] as int) + 1;
      counted[value['id'] as String] =
          quantity == null ? null : double.parse(quantity);
    }
    if (loseReply) {
      loseReply = false;
      throw TimeoutException('Response lost');
    }
  }
}

Widget app(
  Widget child,
  InventoryTestRepository repo, {
  bool manager = true,
  bool dark = false,
}) =>
    ProviderScope(
      overrides: [
        inventoryRepositoryProvider.overrideWithValue(repo),
        aiRepositoryProvider.overrideWithValue(InventoryTestAi()),
        currentUserIdProvider.overrideWithValue('manager'),
        activeVenueProvider.overrideWith(
          (ref) => Venue(
            id: 'venue',
            organizationId: 'org',
            name: 'Restaurant',
            createdAt: DateTime(2026),
          ),
        ),
        canManageActiveVenueProvider.overrideWith((ref) async => manager),
      ],
      child: MaterialApp(
        theme: dark ? AppTheme.dark() : AppTheme.light(),
        home: child,
      ),
    );

void main() {
  Future<void> parseImport(
    WidgetTester tester,
    ImportTestRepository repo,
  ) async {
    tester.view.physicalSize = const Size(1024, 1366);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);
    await tester
        .pumpWidget(app(const InventoryImportScreen(scope: scope), repo));
    await tester.pumpAndSettle();
    await tester.enterText(find.byType(TextField).first, '12 bottles of vodka');
    await tester.tap(find.text('Parse for review'));
    await tester.pumpAndSettle();
  }

  Future<void> reviewImport(WidgetTester tester) async {
    await tester.tap(find.text('Review'));
    await tester.pumpAndSettle();
    await tester.tap(find.byType(DropdownButtonFormField<String>).last);
    await tester.pumpAndSettle();
    await tester.tap(find.textContaining('Main Bar').last);
    await tester.pumpAndSettle();
    await tester.tap(find.byType(CheckboxListTile));
    await tester.pump();
  }

  testWidgets('pending import blocks back and same-frame double submission',
      (tester) async {
    final repo = ImportTestRepository();
    final pending = Completer<void>();
    repo.result = () => pending.future;
    await parseImport(tester, repo);
    await reviewImport(tester);
    final submit = tester
        .widget<FilledButton>(
          find.widgetWithText(FilledButton, 'Confirm receiving'),
        )
        .onPressed!;
    submit();
    submit();
    await tester.pump();
    expect(repo.operationIds, hasLength(1));
    await tester.pageBack();
    await tester.pumpAndSettle();
    expect(find.text('Confirm parsed line'), findsOneWidget);
    pending.complete();
    await tester.pumpAndSettle();
    expect(find.text('Confirm parsed line'), findsNothing);
    expect(find.byIcon(Icons.check_circle_outline), findsOneWidget);
    expect(find.text('Review'), findsNothing);
  });

  testWidgets(
      'reopening a line after an uncertain save reuses its operation ID',
      (tester) async {
    final repo = ImportTestRepository();
    repo.result = () async => throw TimeoutException('Response lost');
    await parseImport(tester, repo);
    await reviewImport(tester);
    await tester.tap(find.text('Confirm receiving'));
    await tester.pumpAndSettle();
    await tester.pageBack();
    await tester.pumpAndSettle();
    repo.result = null;
    await reviewImport(tester);
    await tester.tap(find.text('Confirm receiving'));
    await tester.pumpAndSettle();
    expect(repo.operationIds, hasLength(2));
    expect(repo.operationIds[1], repo.operationIds[0]);
    expect(find.byIcon(Icons.check_circle_outline), findsOneWidget);
  });

  testWidgets('tablet dark theme dashboard and count layout remain usable',
      (tester) async {
    tester.view.physicalSize = const Size(1024, 1366);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);
    final repo = InventoryTestRepository();
    await tester.pumpWidget(app(const InventoryListScreen(), repo, dark: true));
    await tester.pumpAndSettle();
    expect(find.text('Inventory value'), findsOneWidget);
    expect(tester.takeException(), isNull);
    await tester.pumpWidget(
      app(
        InventoryCountScreen(scope: scope, count: count),
        repo,
        dark: true,
      ),
    );
    await tester.pumpAndSettle();
    expect(find.byType(TextField), findsNWidgets(2));
    expect(tester.takeException(), isNull);
  });
  testWidgets(
      'AI parse creates review suggestions and cannot automatically change stock',
      (tester) async {
    final repo = InventoryTestRepository();
    await tester
        .pumpWidget(app(const InventoryImportScreen(scope: scope), repo));
    await tester.pumpAndSettle();
    await tester.enterText(
      find.byType(TextField).first,
      r'Tito’s Vodka 1 L 12 bottles $24.50',
    );
    await tester.tap(find.text('Parse for review'));
    await tester.pumpAndSettle();
    expect(find.textContaining('100% name confidence'), findsOneWidget);
    expect(find.text('Review'), findsOneWidget);
    expect(repo.saved, isNull);
    // Fake throws for any unimplemented write method: parsing only uses AI and reads.
    expect(tester.takeException(), isNull);
  });
  testWidgets(
      'dashboard shows value, outstanding counts and below-par attention on mobile',
      (tester) async {
    tester.view.physicalSize = const Size(390, 844);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);
    await tester.pumpWidget(
      app(const InventoryListScreen(), InventoryTestRepository()),
    );
    await tester.pumpAndSettle();
    expect(find.text('Inventory Hub'), findsOneWidget);
    expect(find.text('\$85.75'), findsOneWidget);
    expect(find.text('Not counted'), findsOneWidget);
    expect(find.text('1 stock locations are below par'), findsOneWidget);
    expect(find.text('Start count'), findsOneWidget);
    expect(tester.takeException(), isNull);
  });
  testWidgets('staff dashboard has no write entry points', (tester) async {
    await tester.pumpWidget(
      app(
        const InventoryListScreen(),
        InventoryTestRepository(),
        manager: false,
      ),
    );
    await tester.pumpAndSettle();
    expect(find.text('Start count'), findsNothing);
    expect(find.text('Receive'), findsNothing);
    expect(find.byTooltip('Review invoice or count sheet'), findsNothing);
  });
  testWidgets(
      'count enters decimals inline and partial completion preserves blank rows',
      (tester) async {
    final repo = InventoryTestRepository();
    await tester.pumpWidget(
      app(InventoryCountScreen(scope: scope, count: count), repo),
    );
    await tester.pumpAndSettle();
    expect(find.text('0 / 2 counted'), findsOneWidget);
    await tester.enterText(find.byType(TextField).first, '4.5');
    await tester.pump();
    expect(find.text('1 / 2 counted'), findsOneWidget);
    await tester.tap(find.text('Complete count'));
    await tester.pumpAndSettle();
    expect(
      repo.saved,
      isNull,
    ); // confirmation is required before any inventory mutation
    await tester.tap(find.text('Confirm'));
    await tester.pumpAndSettle();
    expect(repo.saved, [
      {'id': 'line1', 'edit_revision': 0, 'quantity': '4.5'},
    ]);
    expect(repo.completed, true);
    expect(find.text('Known variance value: -\$49.00'), findsOneWidget);
    expect(find.text('Not counted • stock unchanged'), findsOneWidget);
    expect(tester.takeException(), isNull);
  });
  test('inventoryError keeps server-authored wording and hides database text',
      () {
    expect(
      inventoryError(
        const PostgrestException(
          message: 'Insufficient stock; negative inventory is not allowed',
          code: '22023',
        ),
      ),
      'Insufficient stock; negative inventory is not allowed',
    );
    expect(
      inventoryError(
        const PostgrestException(
          message: 'duplicate key value violates unique constraint '
              '"inventory_areas_venue_id_name_key"',
          code: '23505',
        ),
      ),
      'Could not save. Please try again.',
    );
  });

  String fieldText(WidgetTester tester, Finder field) =>
      tester.widget<TextField>(field).controller!.text;

  testWidgets(
      "a reload shows another manager's count and the next save leaves it alone",
      (tester) async {
    final repo = CountingRepository();
    await tester.pumpWidget(
      app(InventoryCountScreen(scope: scope, count: count), repo),
    );
    await tester.pumpAndSettle();
    // Another device counts the second row while this screen is open.
    repo.counted['line2'] = 7;

    await tester.enterText(find.byType(TextField).first, '5');
    await tester.tap(find.text('Save progress'));
    await tester.pumpAndSettle();
    expect(repo.saves.last, [
      {'id': 'line1', 'edit_revision': 0, 'quantity': '5'},
    ]);
    // The reload after the save brought the other device's value into the untouched field.
    expect(fieldText(tester, find.byType(TextField).last), '7.0');
    expect(find.text('2 / 2 counted'), findsOneWidget);

    await tester.tap(find.text('Save progress'));
    await tester.pumpAndSettle();
    // Neither the other device's row nor this device's "5" (stored as 5.0) is sent again.
    expect(repo.saves.last, isEmpty);
    expect(repo.counted, {'line1': 5.0, 'line2': 7.0});
  });

  testWidgets(
      'a stale edit keeps its original revision until explicitly resolved',
      (tester) async {
    final repo = CountingRepository();
    await tester.pumpWidget(
      app(InventoryCountScreen(scope: scope, count: count), repo),
    );
    await tester.pumpAndSettle();
    await tester.enterText(find.byType(TextField).first, '5');
    repo.counted['line1'] = 6;
    repo.versions['line1'] = 1;
    repo.saveError = const PostgrestException(message: 'stale', code: 'PT409');
    await tester.tap(find.text('Save progress'));
    await tester.pumpAndSettle();
    expect(find.textContaining('Saved: 6.0. Your entry: 5.'), findsOneWidget);
    await tester.tap(find.text('Keep my edit'));
    await tester.pumpAndSettle();
    repo.saveError = null;
    await tester.tap(find.text('Save progress'));
    await tester.pumpAndSettle();
    expect(repo.saves.single.single['edit_revision'], 1);
    expect(repo.counted['line1'], 5);
  });

  testWidgets('entries that were saved before the connection dropped are kept',
      (tester) async {
    final repo = CountingRepository()..loseReply = true;
    await tester.pumpWidget(
      app(InventoryCountScreen(scope: scope, count: count), repo),
    );
    await tester.pumpAndSettle();
    await tester.enterText(find.byType(TextField).first, '5');
    await tester.enterText(find.byType(TextField).last, '7');
    await tester.tap(find.text('Save progress'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('Save progress'));
    await tester.pumpAndSettle();

    // Nobody else edited them, so there is nothing to choose between and nothing left to save.
    expect(find.textContaining('Another'), findsNothing);
    expect(find.text('Keep my edit'), findsNothing);
    expect(find.text('Your entries are saved.'), findsOneWidget);
    expect(repo.counted, {'line1': 5.0, 'line2': 7.0});
    await tester.enterText(find.byType(TextField).first, '6');
    await tester.tap(find.text('Save progress'));
    await tester.pumpAndSettle();
    expect(repo.saves.last, [
      {'id': 'line1', 'edit_revision': 1, 'quantity': '6'},
    ]);
  });

  testWidgets('a reload does not replace an entry that is still unsaved',
      (tester) async {
    final repo = CountingRepository();
    await tester.pumpWidget(
      app(InventoryCountScreen(scope: scope, count: count), repo),
    );
    await tester.pumpAndSettle();
    await tester.enterText(find.byType(TextField).last, '3');
    await tester.pump();

    repo.counted
      ..['line1'] = 9
      ..['line2'] = 8;
    ProviderScope.containerOf(
      tester.element(find.byType(InventoryCountScreen)),
    ).invalidate(inventoryCountLinesProvider('count'));
    await tester.pumpAndSettle();

    expect(fieldText(tester, find.byType(TextField).first), '9.0');
    expect(fieldText(tester, find.byType(TextField).last), '3');
    await tester.tap(find.text('Save progress'));
    await tester.pumpAndSettle();
    expect(repo.saves.last, [
      {'id': 'line2', 'edit_revision': 0, 'quantity': '3'},
    ]);
  });

  testWidgets(
      'a count closed on another device stops being editable after a refused save',
      (tester) async {
    final repo = CountingRepository();
    await tester.pumpWidget(
      app(InventoryCountScreen(scope: scope, count: count), repo),
    );
    await tester.pumpAndSettle();
    repo
      ..status = 'completed'
      ..saveError = const PostgrestException(
        message: 'This count is already closed; refresh before saving',
        code: '22023',
      );

    await tester.enterText(find.byType(TextField).first, '5');
    await tester.tap(find.text('Save progress'));
    await tester.pumpAndSettle();

    expect(
      find.text('This count is already closed; refresh before saving'),
      findsOneWidget,
    );
    expect(find.text('Count summary'), findsOneWidget);
    expect(find.text('Save progress'), findsNothing);
    expect(fieldText(tester, find.byType(TextField).first), isEmpty);
  });

  testWidgets(
      'an unanswered stock action keeps its operation ID for a retry, but not '
      'for an identical action much later', (tester) async {
    final repo = ImportTestRepository()
      ..result = () async => throw TimeoutException('Response lost');
    var now = DateTime(2026, 10, 7, 12);
    await tester.pumpWidget(
      app(
        Scaffold(
          body: Builder(
            builder: (context) => TextButton(
              onPressed: () => showInventoryAction(
                context,
                scope,
                snapshot,
                snapshot.stock.single,
                'RECEIVE',
                now: () => now,
              ),
              child: const Text('open'),
            ),
          ),
        ),
        repo,
      ),
    );
    Future<void> openAndSubmit() async {
      await tester.tap(find.text('open'));
      await tester.pumpAndSettle();
      await tester.enterText(
        find.widgetWithText(TextFormField, 'Quantity'),
        '2',
      );
      await tester.tap(find.text('Confirm receive'));
      await tester.pumpAndSettle();
    }

    await openAndSubmit();
    // Retried in the same sheet, then again from a reopened sheet a few minutes later.
    await tester.tap(find.text('Confirm receive'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('Cancel'));
    await tester.pumpAndSettle();
    now = now.add(const Duration(minutes: 5));
    await openAndSubmit();
    expect(repo.operationIds, hasLength(3));
    expect(repo.operationIds.toSet(), hasLength(1));
    await tester.tap(find.text('Cancel'));
    await tester.pumpAndSettle();

    // The same receipt entered much later is a new delivery, not a retry: with the old ID
    // the server would report success without adding the stock.
    now = now.add(const Duration(minutes: 11));
    repo.result = null;
    await openAndSubmit();
    expect(repo.operationIds.last, isNot(repo.operationIds.first));
    expect(find.text('Confirm receive'), findsNothing);
  });

  testWidgets('a tab cannot be tapped while a count is open, so it asks first',
      (tester) async {
    var moreTaps = 0;
    await tester.pumpWidget(
      app(
        Scaffold(
          body: Navigator(
            onGenerateRoute: (_) => MaterialPageRoute<void>(
              builder: (_) => const InventoryListScreen(),
            ),
          ),
          bottomNavigationBar:
              TextButton(onPressed: () => moreTaps++, child: const Text('Tab')),
        ),
        CountingRepository(),
      ),
    );
    await tester.pumpAndSettle();
    await tester.tap(find.text('Counts').last);
    await tester.pumpAndSettle();
    await tester.tap(find.widgetWithIcon(ListTile, Icons.chevron_right).first);
    await tester.pumpAndSettle();
    expect(find.text('Physical count'), findsOneWidget);
    expect(find.text('Tab').hitTestable(), findsNothing);

    await tester.enterText(find.byType(TextField).first, '5');
    await tester.pump();
    await tester.binding.handlePopRoute();
    await tester.pumpAndSettle();
    expect(find.text('Leave unsaved count?'), findsOneWidget);
    expect(moreTaps, 0);
  });

  testWidgets('invalid count input stays visible without calling repository',
      (tester) async {
    final repo = InventoryTestRepository();
    await tester.pumpWidget(
      app(InventoryCountScreen(scope: scope, count: count), repo),
    );
    await tester.pumpAndSettle();
    await tester.enterText(find.byType(TextField).first, '-1');
    await tester.tap(find.text('Save progress'));
    await tester.pumpAndSettle();
    expect(repo.saved, isNull);
    expect(
      find.text('Tito’s Vodka: Use zero or a positive number'),
      findsOneWidget,
    );
  });
}
