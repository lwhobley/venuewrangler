import 'package:flutter/widgets.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:venuewrangler_mobile/features/schedules/application/schedules_providers.dart';
import 'package:venuewrangler_mobile/features/schedules/data/schedules_repository.dart';
import 'package:venuewrangler_mobile/features/schedules/domain/shift.dart';
import 'package:venuewrangler_mobile/features/time_clock/application/time_clock_providers.dart';
import 'package:venuewrangler_mobile/features/time_clock/data/time_clock_repository.dart';
import 'package:venuewrangler_mobile/features/time_clock/domain/time_entry.dart';

class _Schedules implements SchedulesRepository {
  int reads = 0;

  @override
  Future<List<ShiftSwap>> fetchSwapsForVenue(String venueId) async {
    reads++;
    return const [];
  }

  @override
  dynamic noSuchMethod(Invocation invocation) => throw UnimplementedError();
}

class _Clock implements TimeClockRepository {
  int openReads = 0, boardReads = 0;

  @override
  Future<TimeEntry?> getOpenEntry() async {
    openReads++;
    return null;
  }

  @override
  Future<List<TimeEntry>> getVenueEntries({required String venueId}) async {
    boardReads++;
    return const [];
  }

  @override
  dynamic noSuchMethod(Invocation invocation) => throw UnimplementedError();
}

void main() {
  // These screens stay open behind the tab bar for days, while other people change what they show.
  testWidgets('swaps, clock status and the clock board reload on return',
      (tester) async {
    final schedules = _Schedules();
    final clock = _Clock();
    await tester.pumpWidget(
      ProviderScope(
        overrides: [
          schedulesRepositoryProvider.overrideWithValue(schedules),
          timeClockRepositoryProvider.overrideWithValue(clock),
        ],
        child: Consumer(
          builder: (context, ref, _) {
            ref
              ..watch(shiftSwapsForVenueProvider('v'))
              ..watch(activeTimeEntryProvider('v'))
              ..watch(venueClockBoardProvider('v'));
            return const SizedBox();
          },
        ),
      ),
    );
    await tester.pumpAndSettle();
    expect((schedules.reads, clock.openReads, clock.boardReads), (1, 1, 1));

    for (final state in [
      AppLifecycleState.inactive,
      AppLifecycleState.hidden,
      AppLifecycleState.paused,
      AppLifecycleState.hidden,
      AppLifecycleState.inactive,
      AppLifecycleState.resumed,
    ]) {
      tester.binding.handleAppLifecycleStateChanged(state);
    }
    await tester.pumpAndSettle();
    expect((schedules.reads, clock.openReads, clock.boardReads), (2, 2, 2));
  });
}
