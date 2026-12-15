import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:venuewrangler_mobile/features/crm/presentation/crm_beo_detail_screen.dart';

void main() {
  test('parseChargeCents accepts dollars and up to two decimals only', () {
    expect(parseChargeCents('12'), 1200);
    expect(parseChargeCents('12.5'), 1250);
    expect(parseChargeCents(' 12.50 '), 1250);
    expect(parseChargeCents('0'), isNull);
    expect(parseChargeCents('1.234'), isNull);
    expect(parseChargeCents('-3'), isNull);
    expect(parseChargeCents('abc'), isNull);
  });

  testWidgets('returns the entered charge and survives the close animation',
      (tester) async {
    BeoChargeDraft? result;
    await tester.pumpWidget(
      MaterialApp(
        home: Builder(
          builder: (context) => TextButton(
            onPressed: () async => result = await AddBeoChargeDialog.show(
              context,
              save: (_, __) async {},
            ),
            child: const Text('open'),
          ),
        ),
      ),
    );
    await tester.tap(find.text('open'));
    await tester.pumpAndSettle();

    await tester.enterText(
      find.widgetWithText(TextFormField, 'Description'),
      'Linen rental',
    );
    await tester.enterText(
      find.widgetWithText(TextFormField, 'Amount'),
      '45.5',
    );
    await tester.tap(find.text('Add'));
    // Frames during the exit animation rebuild the fields; with disposed controllers this threw.
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 100));
    await tester.pumpAndSettle();

    expect(tester.takeException(), isNull);
    expect(result?.description, 'Linen rental');
    expect(result?.cents, 4550);
  });

  testWidgets('rejects an empty form and a bad amount', (tester) async {
    await tester.pumpWidget(
      MaterialApp(
        home: Builder(
          builder: (context) => TextButton(
            onPressed: () => AddBeoChargeDialog.show(
              context,
              save: (_, __) async => fail('an invalid form must not be saved'),
            ),
            child: const Text('open'),
          ),
        ),
      ),
    );
    await tester.tap(find.text('open'));
    await tester.pumpAndSettle();

    await tester.tap(find.text('Add'));
    await tester.pumpAndSettle();

    expect(find.text('Enter a description'), findsOneWidget);
    expect(
      find.text('Enter a positive amount, up to 2 decimals'),
      findsOneWidget,
    );
  });
  testWidgets(
      'stays open until the save succeeds and sends one request ID for every attempt',
      (tester) async {
    final attempts = <String>[];
    var pending = Completer<void>();
    BeoChargeDraft? result;
    var closed = false;
    await tester.pumpWidget(
      MaterialApp(
        home: Builder(
          builder: (context) => TextButton(
            onPressed: () async {
              result = await AddBeoChargeDialog.show(
                context,
                save: (draft, requestId) {
                  attempts.add(requestId);
                  return pending.future;
                },
              );
              closed = true;
            },
            child: const Text('open'),
          ),
        ),
      ),
    );
    await tester.tap(find.text('open'));
    await tester.pumpAndSettle();
    await tester.enterText(
      find.widgetWithText(TextFormField, 'Description'),
      'Linen rental',
    );
    await tester.enterText(find.widgetWithText(TextFormField, 'Amount'), '45');

    final add = find.widgetWithText(FilledButton, 'Add');
    await tester.tap(add);
    await tester.pump();
    // Mid-save the dialog cannot be dismissed by tapping outside it.
    await tester.tapAt(const Offset(5, 5));
    await tester.pumpAndSettle();
    expect(closed, isFalse);
    expect(find.text('Adding…'), findsOneWidget);

    pending.completeError(TimeoutException('Response lost'));
    await tester.pumpAndSettle();
    expect(find.text('Could not add charge.'), findsOneWidget);
    expect(closed, isFalse);

    pending = Completer<void>()..complete();
    await tester.tap(add);
    await tester.pumpAndSettle();
    expect(attempts, hasLength(2));
    expect(attempts.last, attempts.first);
    expect(result?.cents, 4500);
  });
}
