import 'dart:async';
import 'dart:convert';
import 'dart:typed_data';

import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:image_picker/image_picker.dart';
import 'package:supabase_flutter/supabase_flutter.dart';
import 'package:venuewrangler_mobile/core/auth/auth_providers.dart';
import 'package:venuewrangler_mobile/core/errors/app_error.dart';
import 'package:venuewrangler_mobile/core/theme/app_theme.dart';
import 'package:venuewrangler_mobile/features/ai/application/ai_providers.dart';
import 'package:venuewrangler_mobile/features/ai/data/ai_repository.dart';
import 'package:venuewrangler_mobile/features/ai/domain/ai_models.dart';
import 'package:venuewrangler_mobile/features/inventory/application/bottle_photo.dart';
import 'package:venuewrangler_mobile/features/inventory/application/inventory_providers.dart';
import 'package:venuewrangler_mobile/features/inventory/data/inventory_repository.dart';
import 'package:venuewrangler_mobile/features/inventory/domain/bottle_count.dart';
import 'package:venuewrangler_mobile/features/inventory/domain/inventory_item.dart';
import 'package:venuewrangler_mobile/features/inventory/domain/inventory_v2.dart';
import 'package:venuewrangler_mobile/features/inventory/presentation/inventory_count_screen.dart';
import 'package:venuewrangler_mobile/features/venues/application/venues_providers.dart';
import 'package:venuewrangler_mobile/features/venues/domain/venue.dart';

const _jpeg =
    '/9j/4AAQSkZJRgABAQAAAQABAAD/2wBDAAYEBQYFBAYGBQYHBwYIChAKCgkJChQODwwQFx'
    'QYGBcUFhYaHSUfGhsjHBYWICwgIyYnKSopGR8tMC0oMCUoKSj/2wBDAQcHBwoIChMKChMo'
    'GhYaKCgoKCgoKCgoKCgoKCgoKCgoKCgoKCgoKCgoKCgoKCgoKCgoKCgoKCgoKCgoKCgoKC'
    'j/wAARCAAgAEADASIAAhEBAxEB/8QAHwAAAQUBAQEBAQEAAAAAAAAAAAECAwQFBgcICQoL'
    '/8QAtRAAAgEDAwIEAwUFBAQAAAF9AQIDAAQRBRIhMUEGE1FhByJxFDKBkaEII0KxwRVS0f'
    'AkM2JyggkKFhcYGRolJicoKSo0NTY3ODk6Q0RFRkdISUpTVFVWV1hZWmNkZWZnaGlqc3R1'
    'dnd4eXqDhIWGh4iJipKTlJWWl5iZmqKjpKWmp6ipqrKztLW2t7i5usLDxMXGx8jJytLT1N'
    'XW19jZ2uHi4+Tl5ufo6erx8vP09fb3+Pn6/8QAHwEAAwEBAQEBAQEBAQAAAAAAAAECAwQF'
    'BgcICQoL/8QAtREAAgECBAQDBAcFBAQAAQJ3AAECAxEEBSExBhJBUQdhcRMiMoEIFEKRob'
    'HBCSMzUvAVYnLRChYkNOEl8RcYGRomJygpKjU2Nzg5OkNERUZHSElKU1RVVldYWVpjZGVm'
    'Z2hpanN0dXZ3eHl6goOEhYaHiImKkpOUlZaXmJmaoqOkpaanqKmqsrO0tba3uLm6wsPExc'
    'bHyMnK0tPU1dbX2Nna4uPk5ebn6Onq8vP09fb3+Pn6/9oADAMBAAIRAxEAPwDzqiiivjj+'
    'kQooooA4Ciiiv7CP5WCiiigDv6KKK/j0/qkKKKKAOAooor+wj+VgooooA//Z';

const _scope = (venueId: 'venue', organizationId: 'org');

InventoryItem _item(String id, String name, String category) => InventoryItem(
      id: id,
      venueId: 'venue',
      name: name,
      categoryId: category,
      updatedAt: DateTime(2026),
    );

InventorySnapshot _snapshot(String status) => InventorySnapshot(
      items: [
        _item('titos', 'Titos', 'liquor'),
        _item('patron', 'Patron Silver', 'liquor'),
        _item('campari', 'Campari', 'liquor'),
        _item('chicken', 'Chicken', 'produce'),
        _item('beer', 'Lager', 'liquor'),
      ],
      categories: [
        InventoryCategory.fromJson(
          {'id': 'liquor', 'name': 'Liquor', 'inventory_group': 'Beverage'},
        ),
        InventoryCategory.fromJson(
          {'id': 'produce', 'name': 'Produce', 'inventory_group': 'Food'},
        ),
      ],
      subcategories: const [],
      areas: const [],
      subAreas: const [],
      stock: const [],
      counts: [_count(status)],
      history: const [],
    );

InventoryCount _count(String status) => InventoryCount.fromJson({
      'id': 'count',
      'status': status,
      'count_type': 'partial',
      'started_at': '2026-10-07T12:00:00Z',
    });

/// Stores rows like the server: a submitted row replaces its breakdown.
class _Repo extends Fake implements InventoryRepository {
  final rows = <Map<String, dynamic>>[
    for (final (id, item, name, place, unit) in [
      ('l1', 'titos', 'Titos', 'Bar 1', 'Each'),
      ('l2', 'patron', 'Patron Silver', 'Bar 1', 'count'),
      ('l3', 'patron', 'Patron Silver', 'Bar 2', 'count'),
      ('l4', 'chicken', 'Chicken', 'Kitchen', 'Each'),
      ('l5', 'beer', 'Lager', 'Bar 1', 'Case'),
    ])
      {
        'id': id,
        'inventory_item_id': item,
        'item_name': name,
        'location_name': place,
        'count_unit': unit,
      },
  ];
  final saves = <List<Map<String, dynamic>>>[];
  Object? error;
  String status = 'in_progress';

  @override
  Future<InventorySnapshot> fetchSnapshot(String v, String o) async =>
      _snapshot(status);
  @override
  Future<List<InventoryItem>> fetchItemsForVenue(String venueId) async =>
      const [];
  @override
  Future<List<InventoryCountLine>> fetchCountLines(String countId) async =>
      [for (final row in rows) InventoryCountLine.fromJson(row)];
  @override
  Future<void> saveCount(
    String countId,
    List<Map<String, dynamic>> values, {
    bool complete = false,
    bool cancel = false,
  }) async {
    if (error != null) throw error!;
    saves.add(values);
    for (final value in values) {
      rows.singleWhere((r) => r['id'] == value['id'])
        ..['counted_quantity'] = value['quantity']
        ..['bottle_detail'] = value['bottles'];
    }
  }
}

class _Ai extends Fake implements AiRepository {
  Future<BottlePhotoReading> Function() answer = () async => _reading();
  int calls = 0;
  @override
  Future<BottlePhotoReading> readBottlePhoto({
    required String venueId,
    required Uint8List photo,
  }) {
    calls++;
    return answer();
  }
}

BottlePhotoReading _reading({
  String? item = 'titos',
  int? level = 60,
  BottlePhotoIssue? issue,
}) =>
    BottlePhotoReading(
      itemId: item,
      labelText: 'Some label',
      levelPercent: level,
      liquidLine: level == null ? null : 0.5,
      issue: issue,
    );

void main() {
  group('BottleCount', () {
    test('legacy suggestions never hide a confirmed bottle count', () {
      for (final suggested in [
        double.nan,
        double.infinity,
        -1,
        101,
        null,
        50.0,
      ]) {
        final line = InventoryCountLine.fromJson({
          ..._Repo().rows.first,
          'bottle_detail': {
            'sealed': 2.0,
            'open': [
              {'percent': 55.0, 'source': 'photo', 'suggested': suggested},
            ],
          },
        });
        expect(line.bottles!.quantity, '2.55');
        final bottle = line.bottles!.open.single;
        expect(bottle.fromPhoto, isTrue);
        expect(bottle.suggested, suggested == 50 ? 50 : null);
      }
    });

    test('adds sealed and open bottles exactly', () {
      const count = BottleCount(
        sealed: 3,
        open: [OpenBottle(percent: 40), OpenBottle(percent: 65)],
      );
      expect(count.quantity, '4.05');
      expect(count.summary, '3 sealed + 2 open (40%, 65%)');
      expect(BottleCount.fromJson(count.toJson()), count);
    });

    test('starts from a number that was typed', () {
      expect(
        BottleCount.fromQuantity('2.5'),
        const BottleCount(sealed: 2, open: [OpenBottle(percent: 50)]),
      );
      expect(BottleCount.fromQuantity('7'), const BottleCount(sealed: 7));
      expect(BottleCount.fromQuantity('0.999'), const BottleCount(sealed: 1));
      expect(BottleCount.fromQuantity(''), const BottleCount());
      expect(BottleCount.fromQuantity('abc'), const BottleCount());
    });

    test('ignores a breakdown it cannot read', () {
      for (final json in [
        null,
        'x',
        <String, dynamic>{},
        {'sealed': 1.5},
        {
          'sealed': 1,
          'open': [
            {'percent': 48.5, 'source': 'photo'},
          ],
        },
      ]) {
        expect(BottleCount.fromJson(json), isNull);
      }
    });

    test('a decimal suggestion or 60.0 does not stop a count from loading', () {
      expect(
        BottleCount.fromJson({
          'sealed': 2.0,
          'open': [
            {'percent': 60.0, 'source': 'photo', 'suggested': 48.5},
            {'percent': 10, 'source': 'photo', 'suggested': 'x'},
          ],
        }),
        const BottleCount(
          sealed: 2,
          open: [
            OpenBottle(percent: 60, fromPhoto: true, suggested: 49),
            OpenBottle(percent: 10, fromPhoto: true),
          ],
        ),
      );
    });

    test('only units that mean one bottle are counted by the bottle', () {
      bool counts(String unit) => countsInBottles(
            InventoryCountLine.fromJson({
              'id': 'l',
              'inventory_item_id': 'titos',
              'item_name': 'Titos',
              'location_name': 'Bar',
              'count_unit': unit,
            }),
            _snapshot('in_progress'),
          );
      for (final unit in ['Each', 'count', 'Bottle', ' bottles ', 'btl.']) {
        expect(counts(unit), isTrue, reason: unit);
      }
      for (final unit in [
        ...inventoryCountUnits.where((u) => u != 'Each' && u != 'Bottle'),
        ...['mL', 'kg', 'g', 'L', 'fl oz', '6-bottle case', 'bottle caps'],
      ]) {
        expect(counts(unit), isFalse, reason: unit);
      }
    });
  });

  test('a photo is sent as image data and the answer is read back', () async {
    late http.Request request;
    final client = SupabaseClient(
      'https://ai.test',
      'public-test-key',
      httpClient: MockClient((r) async {
        request = r;
        return http.Response(
          jsonEncode({
            'result': {
              'item_id': 'titos',
              'label_text': 'TITOS',
              'level_percent': 45,
              'liquid_line': 0.65,
              'issue': null,
            },
          }),
          200,
          request: r,
          headers: {'content-type': 'application/json'},
        );
      }),
    );
    addTearDown(client.dispose);
    final reading = await SupabaseAiRepository(client).readBottlePhoto(
      venueId: 'venue',
      photo: Uint8List.fromList([1, 2, 3]),
    );
    expect(jsonDecode(request.body), {
      'task': 'bottle_photo',
      'venue_id': 'venue',
      'image': 'AQID',
    });
    expect(
      (reading.itemId, reading.levelPercent, reading.liquidLine),
      ('titos', 45, 0.65),
    );
    expect(reading.issue, isNull);
  });

  test('an answer without a usable level is never shown as one', () {
    for (final json in <Map<String, dynamic>>[
      {},
      {'level_percent': 140, 'liquid_line': 0.2},
      {'level_percent': -5},
    ]) {
      final reading = BottlePhotoReading.fromJson(json);
      expect(reading.levelPercent, isNull);
      expect(reading.liquidLine, isNull);
      expect(reading.issue, BottlePhotoIssue.unclear);
    }
  });

  group('count screen', () {
    late _Repo repo;
    late _Ai ai;
    late List<ImageSource> taken;
    late BottlePhoto? Function() camera;

    setUp(() {
      repo = _Repo();
      ai = _Ai();
      taken = [];
      final photo = BottlePhoto(bytes: base64Decode(_jpeg), aspectRatio: 2);
      camera = () => photo;
    });

    Future<void> open(WidgetTester tester, {bool manager = true}) async {
      tester.view.physicalSize = const Size(420, 2600);
      tester.view.devicePixelRatio = 1;
      addTearDown(tester.view.resetPhysicalSize);
      addTearDown(tester.view.resetDevicePixelRatio);
      await tester.pumpWidget(
        ProviderScope(
          overrides: [
            inventoryRepositoryProvider.overrideWithValue(repo),
            aiRepositoryProvider.overrideWithValue(ai),
            bottlePhotoPickerProvider.overrideWithValue((source) async {
              taken.add(source);
              return camera();
            }),
            currentUserIdProvider.overrideWithValue('manager'),
            activeVenueProvider.overrideWith(
              (ref) => Venue(
                id: 'venue',
                organizationId: 'org',
                name: 'Bar',
                createdAt: DateTime(2026),
              ),
            ),
            canManageActiveVenueProvider.overrideWith((ref) async => manager),
          ],
          child: MaterialApp(
            theme: AppTheme.light(),
            home: InventoryCountScreen(
              scope: _scope,
              count: _count(repo.status),
            ),
          ),
        ),
      );
      await tester.pumpAndSettle();
    }

    Future<void> tap(WidgetTester tester, String text) async {
      await tester.tap(find.text(text).last);
      await tester.pumpAndSettle();
    }

    FilledButton add(WidgetTester tester) => tester.widget<FilledButton>(
          find.widgetWithText(FilledButton, 'Add this bottle'),
        );

    testWidgets('only drinks counted by the bottle offer it', (tester) async {
      await open(tester);
      // Titos and both Patron rows; not the chicken, and not the lager counted in cases.
      expect(find.text('Count bottles'), findsNWidgets(3));
      expect(find.text('Photograph a bottle'), findsOneWidget);
    });

    testWidgets('staff and closed counts do not offer it', (tester) async {
      await open(tester, manager: false);
      expect(find.text('Count bottles'), findsNothing);
      expect(find.text('Photograph a bottle'), findsNothing);
    });

    testWidgets('a photo finds the product, and the confirmed level is saved',
        (tester) async {
      await open(tester);
      await tap(tester, 'Photograph a bottle');
      expect(taken, [ImageSource.camera]);
      expect(find.text('Titos'), findsOneWidget);
      expect(find.text('60% left'), findsOneWidget);
      expect(find.byKey(const Key('liquid-line')), findsOneWidget);

      await tester.tap(find.byTooltip('5% less'));
      await tester.pump();
      expect(find.text('The photo suggested 60%.'), findsOneWidget);
      await tap(tester, 'Add this bottle');
      await tester.tap(find.byTooltip('One more sealed bottle'));
      await tester.pump();
      expect(find.text('Total: 1.55'), findsOneWidget);
      expect(repo.saves, isEmpty, reason: 'nothing is saved until confirmed');
      await tap(tester, 'Use this count');

      expect(repo.saves.single, [
        {
          'id': 'l1',
          'edit_revision': 0,
          'quantity': '1.55',
          'bottles': {
            'sealed': 1,
            'open': [
              {'percent': 55, 'source': 'photo', 'suggested': 60},
            ],
          },
        },
      ]);
      expect(find.text('1 sealed + 1 open (55%)'), findsOneWidget);
      expect(find.text('1.55'), findsOneWidget);
    });

    testWidgets('an unclear photo suggests nothing and cannot be added as is',
        (tester) async {
      ai.answer = () async => _reading(
            level: null,
            issue: BottlePhotoIssue.liquidNotVisible,
          );
      await open(tester);
      await tap(tester, 'Photograph a bottle');
      expect(find.text('Set the level'), findsOneWidget);
      expect(find.textContaining('liquid line is not visible'), findsOneWidget);
      expect(find.byKey(const Key('liquid-line')), findsNothing);
      expect(add(tester).onPressed, isNull);
      await tester.tap(find.byTooltip('5% more'));
      await tester.pump();
      expect(add(tester).onPressed, isNotNull);
    });

    testWidgets('a product counted in two places is left for the person',
        (tester) async {
      ai.answer = () async => _reading(item: 'patron');
      await open(tester);
      await tap(tester, 'Photograph a bottle');
      expect(find.textContaining('Choose which location'), findsOneWidget);
      expect(add(tester).onPressed, isNull);
      await tap(tester, 'Choose');
      expect(find.text('Titos'), findsNothing, reason: 'search is prefilled');
      await tap(tester, 'Bar 2');
      expect(add(tester).onPressed, isNotNull);
      await tap(tester, 'Add this bottle');
      await tap(tester, 'Use this count');
      expect(repo.saves.single.single['id'], 'l3');
    });

    testWidgets('a product outside this count is explained', (tester) async {
      ai.answer = () async => _reading(item: 'campari');
      await open(tester);
      await tap(tester, 'Photograph a bottle');
      expect(
        find.textContaining('looks like Campari, which is not in this count'),
        findsOneWidget,
      );
      expect(add(tester).onPressed, isNull);
    });

    testWidgets('photographing under one product warns about another label',
        (tester) async {
      ai.answer = () async => _reading(item: 'patron');
      await open(tester);
      await tester.tap(find.text('Count bottles').first);
      await tester.pumpAndSettle();
      await tap(tester, 'Take photo');
      expect(find.textContaining('looks like Patron Silver'), findsOneWidget);
      await tap(tester, 'Add this bottle');
      await tap(tester, 'Use this count');
      expect(repo.saves.single.single['id'], 'l1');
    });

    testWidgets('without the AI the level can still be set by hand',
        (tester) async {
      ai.answer = () async => throw const NetworkError();
      await open(tester);
      await tester.tap(find.text('Count bottles').first);
      await tester.pumpAndSettle();
      await tap(tester, 'Take photo');
      expect(find.textContaining('set the level by hand'), findsOneWidget);
      await tester.tap(find.byTooltip('5% more'));
      await tester.pump();
      await tap(tester, 'Add this bottle');
      await tap(tester, 'Use this count');
      expect((repo.saves.single.single['bottles'] as Map)['open'], [
        {'percent': 55, 'source': 'manual', 'suggested': null},
      ]);
    });

    testWidgets('a retake drops the answer for the earlier photo',
        (tester) async {
      final slow = Completer<BottlePhotoReading>();
      ai.answer = () async => _reading(level: 20);
      await open(tester);
      await tap(tester, 'Photograph a bottle');
      ai.answer = () => slow.future;
      await tester.tap(find.text('Retake photo'));
      await tester.pump();
      await tester.pump();
      expect(find.text('Reading the bottle…'), findsOneWidget);
      expect(find.text('20% left'), findsNothing);
      expect(add(tester).onPressed, isNull);
      slow.complete(_reading(level: 80));
      await tester.pumpAndSettle();
      expect(find.text('80% left'), findsOneWidget);
    });

    testWidgets('cancelling the camera returns to the count', (tester) async {
      camera = () => null;
      await open(tester);
      await tap(tester, 'Photograph a bottle');
      expect(find.text('Physical count'), findsOneWidget);
      expect(ai.calls, 0);
      expect(repo.saves, isEmpty);
    });

    testWidgets('a failed save keeps the bottles and sends them next time',
        (tester) async {
      repo.error = http.ClientException('offline');
      await open(tester);
      await tap(tester, 'Photograph a bottle');
      await tap(tester, 'Add this bottle');
      await tap(tester, 'Use this count');
      expect(find.textContaining('Check your connection'), findsOneWidget);
      expect(find.text('0.6'), findsOneWidget);
      repo.error = null;
      await tap(tester, 'Save progress');
      expect(repo.saves.single.single['bottles'], isNotNull);
    });

    testWidgets('typing a different number replaces the bottle count',
        (tester) async {
      await open(tester);
      await tap(tester, 'Photograph a bottle');
      await tap(tester, 'Add this bottle');
      await tap(tester, 'Use this count');
      await tester.enterText(find.byType(TextField).first, '3');
      await tester.pump();
      expect(find.textContaining('sealed +'), findsNothing);
      await tap(tester, 'Save progress');
      expect(repo.saves.last, [
        {'id': 'l1', 'edit_revision': 1, 'quantity': '3'},
      ]);
    });

    testWidgets('accepting a rounded count untouched keeps the typed number',
        (tester) async {
      await open(tester);
      await tester.enterText(find.byType(TextField).first, '2.995');
      await tester.pump();
      await tester.tap(find.text('Count bottles').first);
      await tester.pumpAndSettle();
      expect(find.text('Total: 3'), findsOneWidget);
      await tap(tester, 'Use this count');
      expect(repo.saves, isEmpty);
      expect(find.text('2.995'), findsOneWidget);

      // A number bottles can express is saved as before.
      await tester.enterText(find.byType(TextField).first, '2.5');
      await tester.pump();
      await tester.tap(find.text('Count bottles').first);
      await tester.pumpAndSettle();
      await tap(tester, 'Use this count');
      expect(repo.saves.single.single['quantity'], '2.5');
    });

    testWidgets('saving one product leaves other typed rows unsaved',
        (tester) async {
      await open(tester);
      await tester.enterText(find.byType(TextField).at(3), '12');
      await tap(tester, 'Photograph a bottle');
      await tap(tester, 'Add this bottle');
      await tap(tester, 'Use this count');
      expect(repo.saves.single.single['id'], 'l1');
      expect(find.text('12'), findsOneWidget);
      await tester.pumpAndSettle(const Duration(seconds: 5));
      await tap(tester, 'Save progress');
      expect(repo.saves.last, [
        {'id': 'l4', 'edit_revision': 0, 'quantity': '12'},
      ]);
    });

    testWidgets('leaving with unsaved bottles asks first', (tester) async {
      await open(tester);
      await tester.tap(find.text('Count bottles').first);
      await tester.pumpAndSettle();
      await tap(tester, 'Add by hand');
      await tester.tap(find.byType(CloseButton));
      await tester.pumpAndSettle();
      expect(find.text('Discard these bottles?'), findsOneWidget);
      await tap(tester, 'Confirm');
      expect(find.text('Physical count'), findsOneWidget);
      expect(repo.saves, isEmpty);
    });

    testWidgets('a completed count still shows how it was counted',
        (tester) async {
      repo.status = 'completed';
      repo.rows.first
        ..['counted_quantity'] = 2.4
        ..['bottle_detail'] = {
          'sealed': 2,
          'open': [
            {'percent': 40, 'source': 'photo', 'suggested': 45},
          ],
        };
      await open(tester);
      expect(find.text('2 sealed + 1 open (40%)'), findsOneWidget);
      expect(find.text('Count bottles'), findsNothing);
    });
  });
}
