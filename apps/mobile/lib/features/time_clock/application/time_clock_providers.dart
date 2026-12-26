import 'dart:async';

import 'package:flutter/foundation.dart' show kIsWeb;
import 'package:flutter/widgets.dart' show AppLifecycleListener;
import 'package:flutter_riverpod/flutter_riverpod.dart';

import 'dart:io' show Platform;

import '../../../core/location/location_service.dart';
import '../../../core/network/supabase_providers.dart';
import '../../../core/security/app_attest_providers.dart';
import '../../../core/security/play_integrity_service.dart';
import '../data/attested_punch_client.dart';
import '../data/time_clock_repository.dart';
import '../domain/time_entry.dart';

final playIntegrityServiceProvider =
    Provider<PlayIntegrityService>((ref) => PlayIntegrityService());

/// Device proof for punches: App Attest on iOS, Play Integrity on Android, none elsewhere.
final punchProofProviderProvider = Provider<PunchProofProvider>((ref) {
  final appAttest = ref.watch(appAttestServiceProvider);
  final playIntegrity = ref.watch(playIntegrityServiceProvider);
  return PlatformPunchProofProvider(
    iosAssertion: appAttest.generateAssertion,
    androidToken: playIntegrity.requestToken,
    platform: () => kIsWeb
        ? 'web'
        : Platform.isIOS
            ? 'ios'
            : Platform.isAndroid
                ? 'android'
                : 'other',
  );
});

/// When true, the app never falls back to direct `time_entries` writes if the attested
/// punch edge function is unavailable. Set via `--dart-define=TIME_CLOCK_REQUIRE_ATTESTED=true`
/// for production once `TIME_CLOCK_ATTESTATION_MODE=enforce` and
/// `platform_settings.require_attested_punches` are on. Local/dev leave this unset (false).
const bool kTimeClockRequireAttested = bool.fromEnvironment(
  'TIME_CLOCK_REQUIRE_ATTESTED',
  defaultValue: false,
);

final timeClockRepositoryProvider = Provider<TimeClockRepository>((ref) {
  final client = ref.watch(supabaseClientProvider);
  return SupabaseTimeClockRepository(
    client,
    attestedPunches: AttestedPunchClient.forClient(
      client,
      proof: ref.watch(punchProofProviderProvider),
      requireAttested: kTimeClockRequireAttested,
    ),
  );
});

final locationServiceProvider =
    Provider<LocationService>((ref) => const GeolocatorLocationService());

/// Whether this build may create punches. Punches carry a client-reported GPS fix, which a
/// browser cannot vouch for (DevTools can spoof it and `isMocked` is always false there), so
/// clock in/out and breaks are mobile-only; history and the clock board stay readable on web.
final timeClockPunchSupportedProvider = Provider<bool>((ref) => !kIsWeb);

/// Loads the user's single open entry across all venues. Loads requested together, before the
/// current microtask turn ends, share one query, so a screen that watches or invalidates both
/// [activeTimeEntryProvider] and [openElsewhereTimeEntryProvider] fetches it once. Nothing is
/// kept past that turn: every later load, including invalidating just one of the two, queries
/// again, so a refresh never returns an entry fetched before the punch it follows.
final _openTimeEntryLoaderProvider =
    Provider<Future<TimeEntry?> Function()>((ref) {
  final repository = ref.watch(timeClockRepositoryProvider);
  Future<TimeEntry?>? sameTurn;
  return () {
    final shared = sameTurn;
    if (shared != null) return shared;
    scheduleMicrotask(() => sameTurn = null);
    return sameTurn = repository.getOpenEntry();
  };
});

/// The time clock tab stays open for days while a manager corrects a punch, or the person clocks
/// out on another device, so what it shows is loaded again when they return to the app.
void _reloadOnResume(Ref ref) {
  final lifecycle = AppLifecycleListener(onResume: ref.invalidateSelf);
  ref.onDispose(lifecycle.dispose);
}

/// The user's open entry when it is at [venueId] (null otherwise, including when they are
/// clocked in at another venue). Clock-out and breaks operate on this entry only.
final activeTimeEntryProvider =
    FutureProvider.autoDispose.family<TimeEntry?, String>((ref, venueId) async {
  _reloadOnResume(ref);
  final open = await ref.watch(_openTimeEntryLoaderProvider)();
  return open != null && open.venueId == venueId ? open : null;
});

/// The user's open entry when it is at a different venue than [venueId] (null otherwise).
final openElsewhereTimeEntryProvider =
    FutureProvider.autoDispose.family<TimeEntry?, String>((ref, venueId) async {
  _reloadOnResume(ref);
  final open = await ref.watch(_openTimeEntryLoaderProvider)();
  return open != null && open.venueId != venueId ? open : null;
});

final myTimeEntriesProvider =
    FutureProvider.autoDispose.family<List<TimeEntry>, String>((ref, venueId) {
  return ref.watch(timeClockRepositoryProvider).getMyEntries(venueId: venueId);
});

final venueClockBoardProvider =
    FutureProvider.autoDispose.family<List<TimeEntry>, String>((ref, venueId) {
  _reloadOnResume(ref);
  return ref
      .watch(timeClockRepositoryProvider)
      .getVenueEntries(venueId: venueId);
});
