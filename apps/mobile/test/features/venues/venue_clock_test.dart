import 'package:flutter_test/flutter_test.dart';
import 'package:venuewrangler_mobile/features/venues/domain/venue_clock.dart';

void main() {
  const newYork = VenueClock('America/New_York');

  group('VenueClock.instantOrNull', () {
    test('an ordinary wall time resolves to its instant', () {
      final wall = DateTime.utc(2026, 6, 10, 19, 30);

      expect(newYork.instantOrNull(wall), DateTime.utc(2026, 6, 10, 23, 30));
    });

    test('a wall time inside the spring-forward gap is refused', () {
      // US clocks jump from 02:00 to 03:00 on March 8, 2026, so 02:30 never happens.
      expect(newYork.instantOrNull(DateTime.utc(2026, 3, 8, 2, 30)), isNull);
    });

    test('the first time after the gap resolves', () {
      expect(
        newYork.instantOrNull(DateTime.utc(2026, 3, 8, 3)),
        DateTime.utc(2026, 3, 8, 7),
      );
    });

    test('a repeated fall-back wall time resolves to the earlier instant', () {
      // 01:30 happens twice on November 1, 2026; the daylight (earlier) one is used.
      expect(
        newYork.instantOrNull(DateTime.utc(2026, 11, 1, 1, 30)),
        DateTime.utc(2026, 11, 1, 5, 30),
      );
    });
  });
}
