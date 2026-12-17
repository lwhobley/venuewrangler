import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../../core/errors/app_error.dart';
import '../../../core/privacy/screen_security.dart';
import '../../venues/application/venues_providers.dart';
import '../application/toast_providers.dart';
import '../domain/toast_models.dart';
import 'toast_sync_status.dart';

/// Sales, tips and wages per employee from Toast. Venue managers only: the page refuses anyone
/// else, and the server refuses them too (`toast_sales_summary`). Routed at
/// `/integrations/toast/sales`.
class ToastSalesScreen extends ConsumerStatefulWidget {
  const ToastSalesScreen({super.key});

  @override
  ConsumerState<ToastSalesScreen> createState() => _ToastSalesScreenState();
}

class _ToastSalesScreenState extends ConsumerState<ToastSalesScreen> {
  int _days = 14;

  @override
  Widget build(BuildContext context) {
    final venue = ref.watch(activeVenueProvider);
    final canManage = ref.watch(canManageActiveVenueProvider);

    Widget body;
    if (venue == null) {
      body = const Center(child: Text('No venue selected.'));
    } else if (canManage.isLoading) {
      body = const Center(child: CircularProgressIndicator());
    } else if (canManage.valueOrNull != true) {
      body = const Center(
        child: Padding(
          padding: EdgeInsets.all(24),
          child: Text(
            'Sales, tips and wages are visible to venue managers only.',
            textAlign: TextAlign.center,
          ),
        ),
      );
    } else {
      final args = (venueId: venue.id, days: _days);
      final reportAsync = ref.watch(toastSalesReportProvider(args));
      final connection =
          ref.watch(toastConnectionProvider(venue.id)).valueOrNull;
      body = Column(
        children: [
          Padding(
            padding: const EdgeInsets.fromLTRB(16, 12, 16, 4),
            child: SegmentedButton<int>(
              segments: const [
                ButtonSegment(value: 7, label: Text('7 days')),
                ButtonSegment(value: 14, label: Text('14 days')),
                ButtonSegment(value: 30, label: Text('30 days')),
              ],
              selected: {_days},
              onSelectionChanged: (value) =>
                  setState(() => _days = value.first),
            ),
          ),
          if (connection != null &&
              (connection.lastSyncStatus == 'partial' ||
                  connection.lastSyncStatus == 'failed'))
            Padding(
              padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 8),
              child: Text(toastSyncStatus(context, connection)),
            ),
          Expanded(
            child: reportAsync.when(
              loading: () => const Center(child: CircularProgressIndicator()),
              error: (error, _) => Center(
                child: Padding(
                  padding: const EdgeInsets.all(24),
                  child: Column(
                    mainAxisSize: MainAxisSize.min,
                    children: [
                      Text(
                        error is AppError
                            ? error.message
                            : 'Could not load sales. Try again when online.',
                        textAlign: TextAlign.center,
                      ),
                      TextButton(
                        onPressed: () =>
                            ref.invalidate(toastSalesReportProvider(args)),
                        child: const Text('Retry'),
                      ),
                    ],
                  ),
                ),
              ),
              data: (report) => RefreshIndicator(
                onRefresh: () async {
                  ref.invalidate(toastConnectionProvider(venue.id));
                  ref.invalidate(toastSalesReportProvider(args));
                  await ref.read(toastSalesReportProvider(args).future);
                },
                child: _ReportView(report: report, days: _days),
              ),
            ),
          ),
        ],
      );
    }

    return SecureScreen(
      child: Scaffold(
        appBar: AppBar(title: const Text('Sales & tips')),
        body: body,
      ),
    );
  }
}

class _ReportView extends StatelessWidget {
  const _ReportView({required this.report, required this.days});

  final ToastSalesReport report;
  final int days;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    if (report.rows.isEmpty) {
      return ListView(
        children: const [
          Padding(
            padding: EdgeInsets.all(24),
            child: Text(
              'No Toast sales in this period yet. Sync Toast from the Toast screen, then pull '
              'down to refresh.',
            ),
          ),
        ],
      );
    }
    final labor = report.laborPercentOfSales;
    return ListView(
      padding: const EdgeInsets.only(bottom: 24),
      children: [
        Padding(
          padding: const EdgeInsets.fromLTRB(16, 8, 16, 0),
          child: Wrap(
            spacing: 12,
            runSpacing: 12,
            children: [
              _Stat(
                label: 'Sales (incl. tax)',
                value: formatToastMoney(report.totalSales),
              ),
              _Stat(label: 'Tips', value: formatToastMoney(report.totalTips)),
              _Stat(
                label: 'Labor (est.)',
                value: formatToastMoney(report.totalLabor),
                detail: labor == null
                    ? null
                    : '${(labor * 100).toStringAsFixed(1)}% of sales incl. tax',
              ),
              _Stat(
                label: 'Hours',
                value: report.totalHours.toStringAsFixed(1),
              ),
            ],
          ),
        ),
        Padding(
          padding: const EdgeInsets.fromLTRB(16, 16, 16, 4),
          child: Text('By employee', style: theme.textTheme.titleMedium),
        ),
        for (final row in report.rows) _EmployeeCard(row: row),
        if (report.daily.isNotEmpty) ...[
          Padding(
            padding: const EdgeInsets.fromLTRB(16, 16, 16, 4),
            child: Text('By day', style: theme.textTheme.titleMedium),
          ),
          for (final day in report.daily)
            ListTile(
              dense: true,
              title: Text(day.businessDate),
              subtitle: Text(
                '${day.hours.toStringAsFixed(1)} h · labor ${formatToastMoney(day.laborCostEstimate)}',
              ),
              trailing: Column(
                mainAxisAlignment: MainAxisAlignment.center,
                crossAxisAlignment: CrossAxisAlignment.end,
                children: [
                  Text(formatToastMoney(day.sales)),
                  Text(
                    'tips ${formatToastMoney(day.totalTips)}',
                    style: theme.textTheme.bodySmall,
                  ),
                ],
              ),
            ),
        ],
        Padding(
          padding: const EdgeInsets.all(16),
          child: Text(
            'Only people already in the app who worked in the last 30 days are included, so '
            'these totals can be lower than Toast\'s own reports. Sales include tax, and the '
            'labor percentage is worked out against sales including tax. Tips are card tips, '
            'declared cash tips and automatic gratuity, less any tips withheld. Labor cost is an '
            'estimate: wage x (regular hours + 1.5 x overtime hours), left out for shifts '
            'Toast reports without a wage. Visible to venue managers only.',
            style: theme.textTheme.bodySmall,
          ),
        ),
      ],
    );
  }
}

class _Stat extends StatelessWidget {
  const _Stat({required this.label, required this.value, this.detail});

  final String label;
  final String value;
  final String? detail;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    return ConstrainedBox(
      constraints: const BoxConstraints(minWidth: 140),
      child: Card(
        margin: EdgeInsets.zero,
        child: Padding(
          padding: const EdgeInsets.all(12),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Text(label, style: theme.textTheme.bodySmall),
              Text(value, style: theme.textTheme.titleLarge),
              if (detail != null)
                Text(detail!, style: theme.textTheme.bodySmall),
            ],
          ),
        ),
      ),
    );
  }
}

class _EmployeeCard extends StatelessWidget {
  const _EmployeeCard({required this.row});

  final ToastSalesRow row;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final wage = row.averageWage;
    return Card(
      margin: const EdgeInsets.symmetric(horizontal: 16, vertical: 4),
      child: Padding(
        padding: const EdgeInsets.all(12),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Row(
              children: [
                Expanded(
                  child: Text(row.name, style: theme.textTheme.titleSmall),
                ),
                Text(
                  '${(row.tipShare * 100).toStringAsFixed(1)}% of tips',
                  style: theme.textTheme.titleSmall,
                ),
              ],
            ),
            const SizedBox(height: 6),
            LinearProgressIndicator(value: row.tipShare.clamp(0, 1).toDouble()),
            const SizedBox(height: 8),
            _Line('Tips', formatToastMoney(row.totalTips)),
            if (row.gratuity > 0 || row.tipsWithheld > 0)
              Padding(
                padding: const EdgeInsets.only(left: 12),
                child: Text(
                  'tips ${formatToastMoney(row.tips)} + gratuity '
                  '${formatToastMoney(row.gratuity)}'
                  '${row.tipsWithheld > 0 ? ' - withheld ${formatToastMoney(row.tipsWithheld)}' : ''}',
                  style: theme.textTheme.bodySmall,
                ),
              ),
            _Line('Sales', '${formatToastMoney(row.sales)} incl. tax'),
            _Line(
              'Hours',
              '${row.totalHours.toStringAsFixed(2)} h'
                  '${row.overtimeHours > 0 ? ' (OT ${row.overtimeHours.toStringAsFixed(2)})' : ''}',
            ),
            _Line(
              'Wage',
              wage == null ? 'Not reported' : '${formatToastMoney(wage)} / h',
            ),
            _Line(
              'Labor (est.)',
              formatToastMoney(row.laborCostEstimate) +
                  (row.entriesWithoutWage > 0
                      ? ' · ${row.entriesWithoutWage} shift${row.entriesWithoutWage == 1 ? '' : 's'} without a wage'
                      : ''),
            ),
          ],
        ),
      ),
    );
  }
}

class _Line extends StatelessWidget {
  const _Line(this.label, this.value);

  final String label;
  final String value;

  @override
  Widget build(BuildContext context) {
    return Padding(
      padding: const EdgeInsets.symmetric(vertical: 1),
      child: Row(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          SizedBox(
            width: 96,
            child: Text(label, style: Theme.of(context).textTheme.bodySmall),
          ),
          Expanded(child: Text(value)),
        ],
      ),
    );
  }
}
