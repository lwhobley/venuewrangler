import 'package:supabase_flutter/supabase_flutter.dart';

import '../../../core/errors/edit_conflict.dart';
import '../../venues/application/venues_providers.dart' show managerShellRoles;

/// Roles that may merge or split tables: supervisor and above, matching the role check in
/// `merge_floor_tables` / `split_floor_tables`. Staff can still change a table's status and
/// assign tables to a reservation. Unknown or missing roles are refused (fail closed); the
/// database enforces the rule either way.
bool canMergeOrSplitTables(String? role) => managerShellRoles.contains(role);

/// Message for a failed floor action. [mergeOrSplit] marks the merge/split calls, whose 42501
/// means the role is below supervisor, or (`invalid_table_selection`) that a selected table
/// is no longer in this venue, and whose 22023 means the selection breaks the merge rule.
String floorActionErrorMessage(
  Object error, {
  bool mergeOrSplit = false,
  bool assignment = false,
}) {
  if (error is PostgrestException && error.code == '42501') {
    if (!mergeOrSplit) return "You don't have permission to change this table.";
    return error.message.contains('invalid_table_selection')
        ? 'One or more selected tables are no longer part of this venue. '
            'Refresh and select again.'
        : 'Only supervisors and managers can merge or split tables.';
  }
  if (error is PostgrestException && isEditConflict(error.code)) {
    return 'Someone else just changed this table. Check the floor and try again.';
  }
  if (mergeOrSplit && error is PostgrestException && error.code == '23P01') {
    return 'These tables are booked by different parties at the same time. Move one booking first.';
  }
  if (mergeOrSplit && error is PostgrestException && error.code == '22023') {
    return 'Only available, unmerged tables on the same floor plan can be merged.';
  }
  if (assignment && error is PostgrestException) {
    if (error.code == '23P01' || error.code == '22023') {
      return 'This table is unavailable for that time. Choose another table.';
    }
    if (error.code == '23505') {
      // The venue's confirmed-event guard raises the same code when the booking is seated.
      return error.message.contains('reservation_hold_conflict')
          ? 'This reservation overlaps a confirmed event.'
          : 'This reservation is already seated.';
    }
    if (error.code == '23514') {
      return 'Check the reservation status and table capacity.';
    }
  }
  return 'Could not update the floor. Please try again.';
}
