import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:venuewrangler_mobile/features/integrations/application/toast_providers.dart';
import 'package:venuewrangler_mobile/features/integrations/domain/toast_models.dart';
import 'package:venuewrangler_mobile/features/integrations/presentation/toast_sales_screen.dart';
import 'package:venuewrangler_mobile/features/venues/application/venues_providers.dart';
import 'package:venuewrangler_mobile/features/venues/domain/venue.dart';

final _venue = Venue(
  id: 'venue-1',
  organizationId: 'org-1',
  name: 'The Lounge',
  createdAt: DateTime(2026),
);

ToastSalesRow _row(
  String name, {
  double tips = 0,
  double sales = 0,
  double share = 0,
  double? wage = 10,
  int withoutWage = 0,
}) =>
    ToastSalesRow(
      employeeGuid: name,
      name: name,
      entries: 2,
      regularHours: 6,
      overtimeHours: 1,
      averageWage: wage,
      laborCostEstimate: wage == null ? 0 : 75,
      entriesWithoutWage: withoutWage,
      sales: sales,
      tips: tips,
      gratuity: 0,
      tipsWithheld: 0,
      totalTips: tips,
      tipShare: share,
    );

Widget _app({required bool manager, required List<Object> calls}) {
  return ProviderScope(
    overrides: [
      activeVenueProvider.overrideWith((ref) => _venue),
      canManageActiveVenueProvider.overrideWith((ref) async => manager),
      toastSalesReportProvider.overrideWith((ref, args) async {
        calls.add(args);
        return ToastSalesReport(
          rows: [
            _row('Ada Lovelace', tips: 65, sales: 300, share: 0.65),
            _row('Bob Builder', tips: 35, sales: 50, share: 0.35, wage: null),
          ],
          daily: const [
            ToastDailySales(
              businessDate: '2026-12-11',
              hours: 8,
              laborCostEstimate: 35,
              sales: 50,
              totalTips: 50,
            ),
          ],
        );
      }),
    ],
    child: const MaterialApp(home: ToastSalesScreen()),
  );
}

void main() {
  testWidgets('a manager sees tip share, sales and wages per employee',
      (tester) async {
    final calls = <Object>[];
    await tester.pumpWidget(_app(manager: true, calls: calls));
    await tester.pumpAndSettle();

    expect(find.text('Ada Lovelace'), findsOneWidget);
    expect(find.text('65.0% of tips'), findsOneWidget);
    expect(find.text('35.0% of tips'), findsOneWidget);
    expect(find.text('\$350.00'), findsOneWidget); // total sales
    expect(find.text('\$100.00'), findsOneWidget); // total tips
    expect(find.text('\$10.00 / h'), findsOneWidget);
    expect(find.text('Not reported'), findsOneWidget);
    await tester.scrollUntilVisible(find.text('2026-12-11'), 300);
    expect(find.text('2026-12-11'), findsOneWidget);
    expect(calls, hasLength(1));
  });

  testWidgets('sales are labelled as including tax', (tester) async {
    await tester.pumpWidget(_app(manager: true, calls: []));
    await tester.pumpAndSettle();

    expect(find.text('Sales (incl. tax)'), findsOneWidget);
    // Labor 75 against sales of 350: the arithmetic is unchanged.
    expect(find.text('21.4% of sales incl. tax'), findsOneWidget);
    expect(find.text('\$300.00 incl. tax'), findsOneWidget);
    await tester.scrollUntilVisible(
      find.textContaining('Sales include tax'),
      300,
    );
    expect(find.textContaining('Sales include tax'), findsOneWidget);
  });

  testWidgets('changing the period asks the server for that many days',
      (tester) async {
    final calls = <Object>[];
    await tester.pumpWidget(_app(manager: true, calls: calls));
    await tester.pumpAndSettle();
    await tester.tap(find.text('30 days'));
    await tester.pumpAndSettle();
    expect(calls.last, (venueId: 'venue-1', days: 30));
  });

  testWidgets(
      'anyone who is not a manager sees nothing and the data is never requested',
      (tester) async {
    final calls = <Object>[];
    await tester.pumpWidget(_app(manager: false, calls: calls));
    await tester.pumpAndSettle();

    expect(
      find.text('Sales, tips and wages are visible to venue managers only.'),
      findsOneWidget,
    );
    expect(find.text('Ada Lovelace'), findsNothing);
    expect(find.textContaining('% of tips'), findsNothing);
    expect(calls, isEmpty);
  });

  test('money formatting', () {
    expect(formatToastMoney(0), '\$0.00');
    expect(formatToastMoney(1234.5), '\$1,234.50');
    expect(formatToastMoney(1234567.891), '\$1,234,567.89');
    expect(formatToastMoney(-12.3), '-\$12.30');
  });

  test('report totals and labor percentage', () {
    final report = ToastSalesReport(
      rows: [
        _row('A', tips: 65, sales: 300),
        _row('B', tips: 35, sales: 50, wage: null),
      ],
      daily: const [],
    );
    expect(report.totalSales, 350);
    expect(report.totalTips, 100);
    expect(report.totalLabor, 75);
    expect(report.totalHours, 14);
    expect(report.laborPercentOfSales, closeTo(75 / 350, 1e-9));
    expect(
      const ToastSalesReport(rows: [], daily: []).laborPercentOfSales,
      isNull,
    );
  });

  test('a sales row parses from the server', () {
    final row = ToastSalesRow.fromJson({
      'employee_guid': 'e1',
      'staff_id': 'u1',
      'employee_name': 'Ada Lovelace',
      'entries': 2,
      'regular_hours': 6,
      'overtime_hours': 1,
      'average_wage': null,
      'labor_cost_estimate': 75.5,
      'entries_without_wage': 2,
      'sales': 300,
      'tips': 60,
      'gratuity': 10,
      'tips_withheld': 5,
      'total_tips': 65,
      'tip_share': 0.65,
    });
    expect(row.averageWage, isNull);
    expect(row.totalHours, 7);
    expect(row.tipShare, 0.65);
    expect(row.staffId, 'u1');
  });
}
