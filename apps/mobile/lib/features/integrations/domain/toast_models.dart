/// Toast connection model. The client only ever sees the non-secret columns of
/// `toast_connections`; the encrypted client secret is excluded by a column-level grant
/// (supabase/migrations/20261219100000_toast_connections.sql).
class ToastConnection {
  const ToastConnection({
    required this.id,
    required this.venueId,
    required this.status,
    required this.apiHostname,
    required this.clientId,
    required this.userAccessType,
    required this.restaurantGuid,
    this.lastVerifiedAt,
    this.lastError,
    this.lastSyncAt,
    this.lastSuccessfulSyncAt,
    this.lastSyncStatus,
  });

  final String id;
  final String venueId;

  /// `connected` or `error` (Toast rejected the stored credentials).
  final String status;
  final String apiHostname;
  final String clientId;
  final String userAccessType;
  final String restaurantGuid;
  final DateTime? lastVerifiedAt;
  final String? lastError;
  final DateTime? lastSyncAt;
  final DateTime? lastSuccessfulSyncAt;

  /// `succeeded`, `partial` or `failed`; null before the first sync finishes.
  final String? lastSyncStatus;

  bool get hasCredentialError => status == 'error';

  /// The hourly sync has missed at least two runs, so something stopped it.
  bool isBehind(DateTime now) =>
      lastSuccessfulSyncAt != null &&
      now.difference(lastSuccessfulSyncAt!) > const Duration(hours: 3);

  /// Whether the numbers on screen may be out of date.
  bool needsAttention(DateTime now) =>
      hasCredentialError ||
      lastSyncStatus == 'partial' ||
      lastSyncStatus == 'failed' ||
      isBehind(now);

  /// Client IDs are not secret, but there is no reason to show the whole value either.
  String get maskedClientId => clientId.length <= 4
      ? clientId
      : '••••${clientId.substring(clientId.length - 4)}';

  factory ToastConnection.fromJson(Map<String, dynamic> json) =>
      ToastConnection(
        id: json['id'] as String,
        venueId: json['venue_id'] as String,
        status: json['status'] as String,
        apiHostname: json['api_hostname'] as String,
        clientId: json['client_id'] as String,
        userAccessType: json['user_access_type'] as String,
        restaurantGuid: json['restaurant_guid'] as String,
        lastVerifiedAt: json['last_verified_at'] == null
            ? null
            : DateTime.tryParse(json['last_verified_at'] as String),
        lastError: json['last_error'] as String?,
        lastSyncAt: json['last_sync_at'] == null
            ? null
            : DateTime.tryParse(json['last_sync_at'] as String),
        lastSuccessfulSyncAt: DateTime.tryParse(
          json['last_successful_sync_at'] as String? ?? '',
        ),
        lastSyncStatus: json['last_sync_status'] as String?,
      );
}

/// A Toast employee from the synced directory, with the team member it is linked to (if any).
class ToastEmployee {
  const ToastEmployee({
    required this.guid,
    this.firstName,
    this.lastName,
    this.chosenName,
    this.email,
    this.deleted = false,
    this.linkedStaffId,
    this.autoLinked = false,
  });

  final String guid;
  final String? firstName;
  final String? lastName;
  final String? chosenName;
  final String? email;
  final bool deleted;
  final String? linkedStaffId;

  /// True when the sync linked this employee by exact email match rather than a manager.
  final bool autoLinked;

  String get displayName {
    final chosen = chosenName?.trim() ?? '';
    final full = [firstName, lastName]
        .whereType<String>()
        .map((part) => part.trim())
        .where((part) => part.isNotEmpty)
        .join(' ');
    if (chosen.isNotEmpty) {
      final last = lastName?.trim() ?? '';
      return last.isEmpty ? chosen : '$chosen $last';
    }
    return full.isEmpty ? 'Unnamed employee' : full;
  }

  factory ToastEmployee.fromJson(
    Map<String, dynamic> json, {
    Map<String, dynamic>? mapping,
  }) =>
      ToastEmployee(
        guid: json['employee_guid'] as String,
        firstName: json['first_name'] as String?,
        lastName: json['last_name'] as String?,
        chosenName: json['chosen_name'] as String?,
        email: json['email'] as String?,
        deleted: json['deleted'] as bool? ?? false,
        linkedStaffId: mapping?['staff_id'] as String?,
        autoLinked: mapping?['auto_linked'] as bool? ?? false,
      );
}

/// One clock-in from Toast. Hours only: wages, tips and sales are read through the sales summary.
class ToastTimeEntry {
  const ToastTimeEntry({
    required this.guid,
    required this.employeeGuid,
    required this.businessDate,
    required this.clockInAt,
    this.clockOutAt,
    required this.regularHours,
    required this.overtimeHours,
    required this.breakMinutes,
  });

  final String guid;
  final String employeeGuid;
  final String businessDate;
  final DateTime clockInAt;
  final DateTime? clockOutAt;
  final double regularHours;
  final double overtimeHours;
  final int breakMinutes;

  bool get isOpen => clockOutAt == null;
  double get totalHours => regularHours + overtimeHours;

  factory ToastTimeEntry.fromJson(Map<String, dynamic> json) => ToastTimeEntry(
        guid: json['time_entry_guid'] as String,
        employeeGuid: json['employee_guid'] as String,
        businessDate: json['business_date'] as String,
        clockInAt: DateTime.parse(json['clock_in_at'] as String),
        clockOutAt: json['clock_out_at'] == null
            ? null
            : DateTime.parse(json['clock_out_at'] as String),
        regularHours: (json['regular_hours'] as num).toDouble(),
        overtimeHours: (json['overtime_hours'] as num).toDouble(),
        breakMinutes: (json['break_minutes'] as num).toInt(),
      );
}

/// Total hours per Toast employee across [entries], regular and overtime kept apart.
Map<String, ({double regular, double overtime})> toastHoursByEmployee(
  Iterable<ToastTimeEntry> entries,
) {
  final totals = <String, ({double regular, double overtime})>{};
  for (final entry in entries) {
    final current = totals[entry.employeeGuid] ?? (regular: 0.0, overtime: 0.0);
    totals[entry.employeeGuid] = (
      regular: current.regular + entry.regularHours,
      overtime: current.overtime + entry.overtimeHours,
    );
  }
  return totals;
}

/// One employee's sales, tips and wages for a period. Managers only: the server refuses anyone
/// else (`toast_sales_summary`), and the money columns are not readable from the table at all.
class ToastSalesRow {
  const ToastSalesRow({
    required this.employeeGuid,
    this.staffId,
    required this.name,
    required this.entries,
    required this.regularHours,
    required this.overtimeHours,
    this.averageWage,
    required this.laborCostEstimate,
    required this.entriesWithoutWage,
    required this.sales,
    required this.tips,
    required this.gratuity,
    required this.tipsWithheld,
    required this.totalTips,
    required this.tipShare,
  });

  final String employeeGuid;
  final String? staffId;
  final String name;
  final int entries;
  final double regularHours;
  final double overtimeHours;

  /// Hours-weighted average of the wages Toast reported; null when it reported none.
  final double? averageWage;

  /// Wage x (regular + 1.5 x overtime hours). An estimate.
  final double laborCostEstimate;
  final int entriesWithoutWage;
  final double sales;

  /// Card tips plus declared cash tips.
  final double tips;

  /// Automatic gratuity (cash and card service charges).
  final double gratuity;
  final double tipsWithheld;

  /// tips + gratuity - withheld.
  final double totalTips;

  /// This employee's fraction (0 to 1) of everyone's total tips in the period.
  final double tipShare;

  double get totalHours => regularHours + overtimeHours;

  factory ToastSalesRow.fromJson(Map<String, dynamic> json) => ToastSalesRow(
        employeeGuid: json['employee_guid'] as String,
        staffId: json['staff_id'] as String?,
        name: json['employee_name'] as String? ?? 'Unnamed employee',
        entries: (json['entries'] as num).toInt(),
        regularHours: (json['regular_hours'] as num).toDouble(),
        overtimeHours: (json['overtime_hours'] as num).toDouble(),
        averageWage: (json['average_wage'] as num?)?.toDouble(),
        laborCostEstimate: (json['labor_cost_estimate'] as num).toDouble(),
        entriesWithoutWage: (json['entries_without_wage'] as num).toInt(),
        sales: (json['sales'] as num).toDouble(),
        tips: (json['tips'] as num).toDouble(),
        gratuity: (json['gratuity'] as num).toDouble(),
        tipsWithheld: (json['tips_withheld'] as num).toDouble(),
        totalTips: (json['total_tips'] as num).toDouble(),
        tipShare: (json['tip_share'] as num).toDouble(),
      );
}

/// One business day's totals across the synced employees.
class ToastDailySales {
  const ToastDailySales({
    required this.businessDate,
    required this.hours,
    required this.laborCostEstimate,
    required this.sales,
    required this.totalTips,
  });

  /// `YYYY-MM-DD`.
  final String businessDate;
  final double hours;
  final double laborCostEstimate;
  final double sales;
  final double totalTips;

  factory ToastDailySales.fromJson(Map<String, dynamic> json) =>
      ToastDailySales(
        businessDate: json['business_date'] as String,
        hours: (json['hours'] as num).toDouble(),
        laborCostEstimate: (json['labor_cost_estimate'] as num).toDouble(),
        sales: (json['sales'] as num).toDouble(),
        totalTips: (json['total_tips'] as num).toDouble(),
      );
}

/// The Sales page's data: per-employee rows and per-day totals for one period.
class ToastSalesReport {
  const ToastSalesReport({required this.rows, required this.daily});

  final List<ToastSalesRow> rows;
  final List<ToastDailySales> daily;

  double get totalSales => rows.fold(0, (sum, r) => sum + r.sales);
  double get totalTips => rows.fold(0, (sum, r) => sum + r.totalTips);
  double get totalLabor => rows.fold(0, (sum, r) => sum + r.laborCostEstimate);
  double get totalHours => rows.fold(0, (sum, r) => sum + r.totalHours);

  /// Estimated labor as a fraction of sales; null when there were no sales.
  double? get laborPercentOfSales =>
      totalSales > 0 ? totalLabor / totalSales : null;
}

/// `$1,234.50`, rounded to cents.
String formatToastMoney(double amount) {
  final negative = amount < 0;
  final fixed = amount.abs().toStringAsFixed(2);
  final parts = fixed.split('.');
  final whole = parts[0].replaceAllMapped(
    RegExp(r'\B(?=(\d{3})+(?!\d))'),
    (_) => ',',
  );
  return '${negative ? '-' : ''}\$$whole.${parts[1]}';
}
