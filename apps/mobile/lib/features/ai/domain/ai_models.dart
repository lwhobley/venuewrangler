/// Result shapes for the four task types the `ai-assistant` Edge Function supports (see
/// supabase/functions/ai-assistant/prompts.ts for the exact JSON contract each one returns).
/// Every field the model could omit is nullable here too — these are hand-written, not
/// freezed, for the same reason as the other Phase 1/2 domain models (see
/// features/organizations/domain/organization.dart): no server-side defaulting to fight.
class StaffImportRow {
  const StaffImportRow({
    required this.fullName,
    this.email,
    this.phone,
    this.roleHint,
  });

  final String fullName;
  final String? email;
  final String? phone;
  final String? roleHint;

  factory StaffImportRow.fromJson(Map<String, dynamic> json) => StaffImportRow(
        fullName: json['full_name'] as String,
        email: json['email'] as String?,
        phone: json['phone'] as String?,
        roleHint: json['role_hint'] as String?,
      );
}

class StaffImportResult {
  const StaffImportResult(this.staff);

  final List<StaffImportRow> staff;

  factory StaffImportResult.fromJson(Map<String, dynamic> json) =>
      StaffImportResult(
        _validRows(json['staff'], StaffImportRow.fromJson),
      );
}

class InventoryLineItem {
  const InventoryLineItem({
    required this.name,
    this.quantity,
    this.unit,
    this.unitCostUsd,
    this.sizeAmount,
    this.sizeUnit,
    this.category,
    this.subcategory,
  });

  final String name;
  final num? quantity;
  final String? unit;
  final num? unitCostUsd;
  final num? sizeAmount;
  final String? sizeUnit, category, subcategory;

  factory InventoryLineItem.fromJson(Map<String, dynamic> json) =>
      InventoryLineItem(
        name: json['name'] as String,
        quantity: json['quantity'] as num?,
        unit: json['unit'] as String?,
        unitCostUsd: json['unit_cost_usd'] as num?,
        sizeAmount: json['size_amount'] as num?,
        sizeUnit: json['size_unit'] as String?,
        category: json['category'] as String?,
        subcategory: json['subcategory'] as String?,
      );
}

class InventoryParseResult {
  const InventoryParseResult(this.items);

  final List<InventoryLineItem> items;

  factory InventoryParseResult.fromJson(Map<String, dynamic> json) =>
      InventoryParseResult(
        _validRows(json['items'], InventoryLineItem.fromJson),
      );
}

class ShiftSuggestion {
  const ShiftSuggestion({
    required this.staffId,
    this.shiftId,
    this.roleLabel,
    this.startTime,
    this.endTime,
    required this.reason,
  });

  final String staffId;
  final String? shiftId;
  final String? roleLabel;
  final String? startTime;
  final String? endTime;
  final String reason;

  factory ShiftSuggestion.fromJson(Map<String, dynamic> json) =>
      ShiftSuggestion(
        staffId: json['staff_id'] as String,
        shiftId: json['shift_id'] as String?,
        roleLabel: json['role_label'] as String?,
        startTime: json['start_time'] as String?,
        endTime: json['end_time'] as String?,
        reason: json['reason'] as String,
      );
}

class SchedulingSuggestionResult {
  const SchedulingSuggestionResult(this.suggestions);

  final List<ShiftSuggestion> suggestions;

  factory SchedulingSuggestionResult.fromJson(Map<String, dynamic> json) =>
      SchedulingSuggestionResult(
        _validRows(json['suggestions'], ShiftSuggestion.fromJson),
      );
}

class WranglerAskResult {
  const WranglerAskResult({required this.answer, required this.needsMoreInfo});

  final String answer;
  final bool needsMoreInfo;

  factory WranglerAskResult.fromJson(Map<String, dynamic> json) =>
      WranglerAskResult(
        answer: json['answer'] as String,
        needsMoreInfo: json['needs_more_info'] as bool? ?? false,
      );
}

class ShiftInsightItem {
  const ShiftInsightItem({
    required this.kind,
    required this.title,
    required this.body,
  });

  final String kind;
  final String title;
  final String body;

  factory ShiftInsightItem.fromJson(Map<String, dynamic> json) =>
      ShiftInsightItem(
        kind: json['kind'] as String? ?? 'shift_summary',
        title: json['title'] as String? ?? 'Shift Insight',
        body: json['body'] as String? ?? '',
      );
}

class ShiftInsightsResult {
  const ShiftInsightsResult(this.insights);

  final List<ShiftInsightItem> insights;

  factory ShiftInsightsResult.fromJson(Map<String, dynamic> json) =>
      ShiftInsightsResult(
        _validRows(json['insights'], ShiftInsightItem.fromJson),
      );
}

/// Why a bottle photo gave no level. The app always lets the person set it by hand.
enum BottlePhotoIssue { noBottle, liquidNotVisible, cutOff, unclear }

/// One reading of a bottle photo. Always a suggestion: a person confirms the level and product.
class BottlePhotoReading {
  const BottlePhotoReading({
    this.itemId,
    this.labelText,
    this.levelPercent,
    this.liquidLine,
    this.issue,
  });

  /// The venue inventory item the label matched, if any.
  final String? itemId;
  final String? labelText;

  /// Percent of a full bottle; null when the photo did not show it clearly.
  final int? levelPercent;

  /// Where the liquid surface was seen, as a fraction of the photo's height from the top.
  final double? liquidLine;
  final BottlePhotoIssue? issue;

  factory BottlePhotoReading.fromJson(Map<String, dynamic> json) {
    final level = (json['level_percent'] as num?)?.round();
    final line = (json['liquid_line'] as num?)?.toDouble();
    final valid = level != null && level >= 0 && level <= 100;
    return BottlePhotoReading(
      itemId: json['item_id'] as String?,
      labelText: json['label_text'] as String?,
      levelPercent: valid ? level : null,
      liquidLine: valid && line != null && line >= 0 && line <= 1 ? line : null,
      issue: switch (json['issue']) {
        'no_bottle' => BottlePhotoIssue.noBottle,
        'liquid_not_visible' => BottlePhotoIssue.liquidNotVisible,
        'bottle_cut_off' => BottlePhotoIssue.cutOff,
        _ => valid ? null : BottlePhotoIssue.unclear,
      },
    );
  }
}

List<T> _validRows<T>(Object? value, T Function(Map<String, dynamic>) parse) {
  if (value is! List) return const [];
  final rows = <T>[];
  for (final row in value) {
    if (row is! Map<String, dynamic>) continue;
    try {
      rows.add(parse(row));
    } on TypeError {
      // A malformed suggestion should not prevent review of the other rows.
    } on FormatException {
      // A malformed suggestion should not prevent review of the other rows.
    }
  }
  return rows;
}
