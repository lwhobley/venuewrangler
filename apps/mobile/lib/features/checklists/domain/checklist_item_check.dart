/// One live checkmark for the current business day (`checklist_item_checks`). On a shared
/// checklist there is at most one per item and everyone at the venue sees it; on a per-person
/// checklist [ownerId] is the person it belongs to.
class ChecklistItemCheck {
  const ChecklistItemCheck({
    required this.id,
    required this.templateId,
    required this.itemId,
    required this.businessDate,
    this.ownerId,
    this.checkedBy,
    required this.checkedAt,
  });

  final String id;
  final String templateId;
  final String itemId;
  final String businessDate;
  final String? ownerId;
  final String? checkedBy;
  final DateTime checkedAt;

  factory ChecklistItemCheck.fromJson(Map<String, dynamic> json) =>
      ChecklistItemCheck(
        id: json['id'] as String,
        templateId: json['template_id'] as String,
        itemId: json['item_id'] as String,
        businessDate: json['business_date'] as String,
        ownerId: json['owner_id'] as String?,
        checkedBy: json['checked_by'] as String?,
        checkedAt: DateTime.parse(json['checked_at'] as String).toLocal(),
      );
}

/// The checks that apply to [userId] on one checklist: shared checks, plus [userId]'s own
/// per-person checks. Managers can read other people's per-person checks, but those are not
/// theirs to tick, so they are left out here. Keyed by item id.
Map<String, ChecklistItemCheck> checksForUser(
  Iterable<ChecklistItemCheck> checks, {
  required String templateId,
  required String? userId,
}) =>
    {
      for (final c in checks)
        if (c.templateId == templateId &&
            (c.ownerId == null || c.ownerId == userId))
          c.itemId: c,
    };
