import 'package:flutter_test/flutter_test.dart';
import 'package:venuewrangler_mobile/features/auth/pin_settings_screen.dart';

void main() {
  final now = DateTime.utc(2026, 12, 16, 12);

  test('a sign-in within the window counts as a fresh step-up', () {
    expect(signedInRecently('2026-12-16T11:55:00.123456+00:00', now), isTrue);
    expect(signedInRecently('2026-12-16T11:50:00Z', now), isTrue);
  });

  test('an older, missing, unparseable or future sign-in does not', () {
    expect(signedInRecently('2026-12-16T11:49:59Z', now), isFalse);
    expect(signedInRecently(null, now), isFalse);
    expect(signedInRecently('not a date', now), isFalse);
    expect(signedInRecently('2026-12-16T12:05:00Z', now), isFalse);
  });
}
