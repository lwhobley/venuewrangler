import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:go_router/go_router.dart';
import 'package:supabase_flutter/supabase_flutter.dart';

import '../../../core/errors/edit_conflict.dart';
import '../../../core/theme/app_radii.dart';
import '../../../core/theme/ops_colors.dart';
import '../../../core/widgets/state_views.dart';
import '../../../core/widgets/status_chip.dart';
import '../../../core/widgets/tab_shortcuts.dart';
import '../../employee/application/employee_providers.dart';
import '../../guests_reservations/application/guests_reservations_providers.dart';
import '../../guests_reservations/domain/reservation.dart';
import '../../venues/application/venue_clock.dart';
import '../../venues/application/venues_providers.dart';
import '../../venues/domain/venue_timezone.dart';
import '../application/floor_providers.dart';
import '../domain/floor_permissions.dart';
import '../domain/floor_table.dart';
import '../domain/table_status_style.dart';
import 'live_floor_map.dart';

class FloorPlanScreen extends ConsumerStatefulWidget {
  const FloorPlanScreen({super.key});

  @override
  ConsumerState<FloorPlanScreen> createState() => _FloorPlanScreenState();
}

class _FloorPlanScreenState extends ConsumerState<FloorPlanScreen> {
  final Set<String> _selectedTableIds = {};
  bool _showMap = true;
  bool _highlightMine = true;
  bool _busy = false;

  Future<void> _runAction(
    Future<void> Function() action, {
    bool mergeOrSplit = false,
    bool assignment = false,
  }) async {
    if (_busy || !mounted) return;
    setState(() => _busy = true);
    try {
      await action();
    } catch (error) {
      if (mounted) {
        // Refused because the floor on screen was out of date.
        if (error is PostgrestException && isEditConflict(error.code)) {
          ref.invalidate(floorTablesStreamProvider);
        }
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(
            content: Text(
              floorActionErrorMessage(
                error,
                mergeOrSplit: mergeOrSplit,
                assignment: assignment,
              ),
            ),
          ),
        );
      }
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  @override
  Widget build(BuildContext context) {
    final activeVenue = ref.watch(activeVenueProvider);
    final tablesStreamAsync = ref.watch(floorTablesStreamProvider);
    final plans = ref.watch(floorPlansProvider).valueOrNull ?? const [];
    final plan =
        plans.where((p) => p.isActive).firstOrNull ?? plans.firstOrNull;
    final mySection = ref.watch(mySectionProvider);
    final mapAvailable = plan != null;
    // Merge and split are supervisor-and-above on the server; staff never see them.
    final canMerge = ref.watch(canMergeFloorTablesProvider);

    return Scaffold(
      appBar: AppBar(
        title: const Text('Floor Plan'),
        actions: [
          if (mapAvailable)
            IconButton(
              icon: Icon(_showMap ? Icons.grid_view : Icons.map_outlined),
              tooltip: _showMap ? 'Show as list' : 'Show floor map',
              onPressed: () => setState(() {
                _showMap = !_showMap;
                _selectedTableIds.clear();
              }),
            ),
          if (ref.watch(canManageActiveVenueProvider).valueOrNull ?? false) ...[
            IconButton(
              icon: const Icon(Icons.edit_location_alt_outlined),
              tooltip: 'Edit layout',
              onPressed: () => context.push('/floor/edit'),
            ),
            IconButton(
              icon: const Icon(Icons.view_in_ar_outlined),
              tooltip: 'Floor plan studio',
              onPressed: () => context.push('/floor/studio'),
            ),
          ],
          if (canMerge && _selectedTableIds.length >= 2 && activeVenue != null)
            IconButton(
              icon: const Icon(Icons.merge_type),
              tooltip: 'Merge Selected Tables',
              onPressed: _busy
                  ? null
                  : () async {
                      final tableIds = _selectedTableIds.toList();
                      await _runAction(
                        () async {
                          await ref.read(floorRepositoryProvider).mergeTables(
                                venueId: activeVenue.id,
                                tableIds: tableIds,
                              );
                          if (mounted) {
                            setState(() => _selectedTableIds.clear());
                          }
                        },
                        mergeOrSplit: true,
                      );
                    },
            ),
          if (_selectedTableIds.isNotEmpty)
            IconButton(
              icon: const Icon(Icons.clear),
              tooltip: 'Clear Selection',
              onPressed: () => setState(() => _selectedTableIds.clear()),
            ),
        ],
        bottom: tabShortcutsFor(ref, floorTabShortcuts),
      ),
      body: tablesStreamAsync.when(
        data: (tables) {
          if (tables.isEmpty) {
            return const EmptyState(
              icon: Icons.table_restaurant,
              message: 'No tables found for this venue',
            );
          }

          if (mapAvailable && _showMap) {
            final planTables = [
              for (final t in tables)
                if (t.floorPlanId == plan.id) t,
            ];
            return Column(
              children: [
                if (mySection != null)
                  Padding(
                    padding: const EdgeInsets.fromLTRB(12, 8, 12, 0),
                    child: Align(
                      alignment: Alignment.centerLeft,
                      child: FilterChip(
                        avatar: const Icon(Icons.map_outlined, size: 18),
                        label: Text('My section: $mySection'),
                        selected: _highlightMine,
                        onSelected: (v) => setState(() => _highlightMine = v),
                      ),
                    ),
                  ),
                Expanded(
                  child: LiveFloorMap(
                    plan: plan,
                    tables: planTables,
                    highlightSection: _highlightMine ? mySection : null,
                    onTableTap: (t) => _showTableActionSheet(context, t),
                  ),
                ),
                const _StatusLegend(),
              ],
            );
          }

          return GridView.builder(
            padding: const EdgeInsets.all(16),
            gridDelegate: const SliverGridDelegateWithFixedCrossAxisCount(
              crossAxisCount: 3,
              crossAxisSpacing: 12,
              mainAxisSpacing: 12,
              childAspectRatio: 1.0,
            ),
            itemCount: tables.length,
            itemBuilder: (context, index) {
              final table = tables[index];
              final isSelected = _selectedTableIds.contains(table.id);

              return _TableGridTile(
                table: table,
                isSelected: isSelected,
                onTap: () {
                  if (_selectedTableIds.isNotEmpty) {
                    setState(() {
                      if (isSelected) {
                        _selectedTableIds.remove(table.id);
                      } else {
                        _selectedTableIds.add(table.id);
                      }
                    });
                  } else {
                    _showTableActionSheet(context, table);
                  }
                },
                // Multi-select exists only to merge, so it is off for staff.
                onLongPress: !canMerge
                    ? null
                    : () {
                        setState(() {
                          if (isSelected) {
                            _selectedTableIds.remove(table.id);
                          } else {
                            _selectedTableIds.add(table.id);
                          }
                        });
                      },
              );
            },
          );
        },
        loading: () => const Center(child: CircularProgressIndicator()),
        error: (_, __) => ErrorState(
          message: 'Could not load the floor. Please try again.',
          onRetry: () => ref.invalidate(floorTablesStreamProvider),
        ),
      ),
    );
  }

  /// The tables a reservation takes when [table] is tapped: every table in its merged group,
  /// or [table] alone when it is not merged.
  List<FloorTable> _assignmentTables(FloorTable table) {
    if (!table.isMerged) return [table];
    final all =
        ref.read(floorTablesStreamProvider).valueOrNull ?? const <FloorTable>[];
    final group = [
      for (final t in all)
        if (t.mergeGroupId == table.mergeGroupId) t,
    ];
    return group.isEmpty ? [table] : group;
  }

  Future<void> _assignReservation(
    FloorTable table, {
    required bool seat,
  }) async {
    final clock = ref.read(venueClockProvider);
    if (!ensureSupported(context, clock)) return;
    final tables = _assignmentTables(table);
    final label = tables.map((t) => t.label).join(' + ');
    final capacity = tables.fold<int>(0, (sum, t) => sum + t.capacity);
    final picked = await showModalBottomSheet<Reservation>(
      context: context,
      isScrollControlled: true,
      builder: (sheet) => SafeArea(
        child: FractionallySizedBox(
          heightFactor: .7,
          child: Column(
            children: [
              ListTile(
                title: Text(
                  seat ? 'Seat at $label' : 'Reserve $label',
                ),
                subtitle: Text(
                  'Up to $capacity guests · ${clock.timezoneId}',
                ),
              ),
              Expanded(
                child: Consumer(
                  builder: (context, ref, _) {
                    final reservations = ref.watch(reservationsListProvider);
                    return reservations.when(
                      loading: () =>
                          const Center(child: CircularProgressIndicator()),
                      error: (_, __) => ErrorState(
                        message: 'Could not load reservations.',
                        onRetry: () => ref.invalidate(reservationsListProvider),
                      ),
                      data: (all) {
                        final now = DateTime.now();
                        // Seating is for parties arriving around now; later bookings are
                        // assigned as future reservations instead.
                        final seatBy = now.add(const Duration(hours: 3));
                        final eligible = all
                            .where(
                              (r) =>
                                  r.venueId == table.venueId &&
                                  r.partySize <= capacity &&
                                  (r.status == 'confirmed' ||
                                      r.status == 'pending') &&
                                  r.reservationTime
                                      .add(Duration(minutes: r.durationMinutes))
                                      .isAfter(now) &&
                                  (seat
                                      ? !r.reservationTime.isAfter(seatBy)
                                      : r.reservationTime.isAfter(now)),
                            )
                            .toList();
                        // A party already seated can move here, or get a table if it was
                        // seated from the reservations list without one.
                        final seated = [
                          if (seat)
                            for (final r in all)
                              if (r.venueId == table.venueId &&
                                  r.isSeated &&
                                  r.partySize <= capacity)
                                r,
                        ]..sort(
                            (a, b) => (b.seatedAt ?? b.reservationTime)
                                .compareTo(a.seatedAt ?? a.reservationTime),
                          );
                        final choices = [...eligible, ...seated];
                        if (choices.isEmpty) {
                          return Center(
                            child: Text(
                              seat
                                  ? 'No reservations starting in the next 3 hours fit this table.'
                                  : 'No open reservations fit this table.',
                            ),
                          );
                        }
                        return ListView.builder(
                          itemCount: choices.length,
                          itemBuilder: (_, i) {
                            final r = choices[i];
                            final wall = clock.wall(r.reservationTime);
                            final when =
                                '${VenueTimezone.formatWallDate(wall)} · ${VenueTimezone.formatWallTime(wall)}';
                            return ListTile(
                              title: Text(
                                '${r.guestName} · ${r.partySize} guests',
                              ),
                              subtitle: Text(
                                r.isSeated
                                    ? 'Already seated · moves to $label\n$when'
                                    : when,
                              ),
                              isThreeLine: r.isSeated,
                              trailing: r.isSeated
                                  ? const Icon(Icons.swap_horiz)
                                  : null,
                              onTap: () => Navigator.pop(sheet, r),
                            );
                          },
                        );
                      },
                    );
                  },
                ),
              ),
            ],
          ),
        ),
      ),
    );
    if (!mounted ||
        picked == null ||
        ref.read(activeVenueProvider)?.id != table.venueId) {
      return;
    }
    await _runAction(
      () async {
        final repo = ref.read(floorRepositoryProvider);
        final tableIds = [for (final t in tables) t.id];
        if (picked.isSeated) {
          await repo.moveSeatedReservation(
            venueId: table.venueId,
            tableIds: tableIds,
            reservationId: picked.id,
          );
        } else {
          final start =
              seat ? DateTime.now().toUtc() : picked.reservationTime.toUtc();
          await repo.assignTables(
            venueId: table.venueId,
            tableIds: tableIds,
            reservationId: picked.id,
            holdType: seat ? 'seated' : 'reserved',
            startsAt: start,
            endsAt: start.add(Duration(minutes: picked.durationMinutes)),
          );
        }
        if (!mounted || ref.read(activeVenueProvider)?.id != table.venueId) {
          return;
        }
        ref.invalidate(reservationsListProvider);
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(
            content: Text(
              picked.isSeated
                  ? 'Moved ${picked.guestName} to $label.'
                  : seat
                      ? 'Seated ${picked.guestName} at $label.'
                      : 'Reserved $label for ${picked.guestName}.',
            ),
          ),
        );
      },
      assignment: true,
    );
  }

  void _showTableActionSheet(BuildContext context, FloorTable table) {
    final activeVenue = ref.read(activeVenueProvider);
    if (activeVenue == null || activeVenue.id != table.venueId) return;

    showModalBottomSheet<void>(
      context: context,
      isScrollControlled: true,
      builder: (sheetCtx) => SafeArea(
        child: ListView(
          shrinkWrap: true,
          children: [
            ListTile(
              title: Text(
                'Table ${table.label}',
                style: Theme.of(context).textTheme.titleMedium,
              ),
              subtitle: Text(
                'Status: ${table.status.toUpperCase()} | Capacity: ${table.capacity}p',
              ),
            ),
            if (table.isMerged)
              const ListTile(
                leading: Icon(Icons.table_restaurant_outlined),
                title:
                    Text('Status changes apply to every table in this group.'),
              ),
            const Divider(height: 1),
            if (table.isReservable && table.status != 'out_of_service')
              ListTile(
                leading: const Icon(Icons.event_outlined),
                title: const Text('Assign future reservation'),
                onTap: () async {
                  Navigator.pop(sheetCtx);
                  await _assignReservation(table, seat: false);
                },
              ),
            if (const {'available', 'reserved', 'held'}.contains(table.status))
              ListTile(
                leading: const Icon(Icons.people_outline),
                title: const Text('Seat reservation now'),
                onTap: () async {
                  Navigator.pop(sheetCtx);
                  await _assignReservation(table, seat: true);
                },
              ),
            ListTile(
              leading: Icon(
                Icons.check_circle_outline,
                color: sheetCtx.ops.success.fg,
              ),
              title: const Text('Mark Available'),
              onTap: () async {
                Navigator.of(sheetCtx).pop();
                await _runAction(() {
                  return ref.read(floorRepositoryProvider).updateTableStatus(
                        venueId: activeVenue.id,
                        tableId: table.id,
                        status: 'available',
                      );
                });
              },
            ),
            ListTile(
              leading: Icon(
                Icons.event_seat_outlined,
                color: sheetCtx.ops.info.fg,
              ),
              title: const Text('Mark Seated'),
              onTap: () async {
                Navigator.of(sheetCtx).pop();
                await _runAction(() {
                  return ref.read(floorRepositoryProvider).updateTableStatus(
                        venueId: activeVenue.id,
                        tableId: table.id,
                        status: 'seated',
                      );
                });
              },
            ),
            ListTile(
              leading: Icon(
                Icons.cleaning_services_outlined,
                color: sheetCtx.ops.warning.fg,
              ),
              title: const Text('Mark Dirty (Needs Bussing)'),
              onTap: () async {
                Navigator.of(sheetCtx).pop();
                await _runAction(() {
                  return ref.read(floorRepositoryProvider).updateTableStatus(
                        venueId: activeVenue.id,
                        tableId: table.id,
                        status: 'dirty',
                      );
                });
              },
            ),
            if (table.isMerged && ref.read(canMergeFloorTablesProvider))
              ListTile(
                leading: Icon(Icons.call_split, color: sheetCtx.ops.vip.fg),
                title: const Text('Split Merged Tables'),
                onTap: () async {
                  Navigator.of(sheetCtx).pop();
                  await _runAction(
                    () {
                      return ref.read(floorRepositoryProvider).splitTables(
                            venueId: activeVenue.id,
                            mergeGroupId: table.mergeGroupId!,
                          );
                    },
                    mergeOrSplit: true,
                  );
                },
              ),
          ],
        ),
      ),
    );
  }
}

class _TableGridTile extends StatelessWidget {
  const _TableGridTile({
    required this.table,
    required this.isSelected,
    required this.onTap,
    required this.onLongPress,
  });

  final FloorTable table;
  final bool isSelected;
  final VoidCallback onTap;
  final VoidCallback? onLongPress;

  @override
  Widget build(BuildContext context) {
    final statusTone = context.ops.of(TableStatusStyle.of(table.status).tone);
    final statusColor = statusTone.fg;

    return InkWell(
      onTap: onTap,
      onLongPress: onLongPress,
      borderRadius: BorderRadius.circular(AppRadii.tile),
      child: AnimatedContainer(
        duration: const Duration(milliseconds: 200),
        decoration: BoxDecoration(
          color: statusTone.bg,
          borderRadius: BorderRadius.circular(AppRadii.tile),
          border: Border.all(
            color: isSelected
                ? Theme.of(context).colorScheme.primary
                : statusColor,
            width: isSelected ? 3.0 : 1.5,
          ),
        ),
        child: Stack(
          children: [
            Center(
              child: Column(
                mainAxisAlignment: MainAxisAlignment.center,
                children: [
                  Text(
                    table.label,
                    style: Theme.of(context)
                        .textTheme
                        .titleLarge
                        ?.copyWith(color: statusColor),
                  ),
                  const SizedBox(height: 4),
                  Text(
                    '${table.capacity} seats',
                    style: Theme.of(context).textTheme.bodySmall,
                  ),
                  const SizedBox(height: 2),
                  Row(
                    mainAxisSize: MainAxisSize.min,
                    children: [
                      Icon(
                        TableStatusStyle.of(table.status).icon,
                        size: 12,
                        color: statusColor,
                      ),
                      const SizedBox(width: 3),
                      Text(
                        table.status.toUpperCase(),
                        style: Theme.of(context)
                            .textTheme
                            .labelSmall
                            ?.copyWith(color: statusColor),
                      ),
                    ],
                  ),
                ],
              ),
            ),
            if (table.isMerged)
              Positioned(
                top: 4,
                right: 4,
                child: Icon(Icons.link, size: 16, color: statusColor),
              ),
            if (isSelected)
              Positioned(
                top: 4,
                left: 4,
                child: Icon(
                  Icons.check_circle,
                  size: 18,
                  color: Theme.of(context).colorScheme.primary,
                ),
              ),
          ],
        ),
      ),
    );
  }
}

class _StatusLegend extends StatelessWidget {
  const _StatusLegend();

  @override
  Widget build(BuildContext context) {
    return SafeArea(
      top: false,
      child: SingleChildScrollView(
        scrollDirection: Axis.horizontal,
        padding: const EdgeInsets.fromLTRB(12, 8, 12, 8),
        child: Row(
          children: [
            for (final entry in TableStatusStyle.all)
              Padding(
                padding: const EdgeInsets.only(right: 6),
                child: StatusChip(
                  label: entry.value.label,
                  tone: entry.value.tone,
                  icon: entry.value.icon,
                  dense: true,
                ),
              ),
          ],
        ),
      ),
    );
  }
}
