import 'dart:async';

import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:venuewrangler_mobile/features/checklists/application/checklists_providers.dart';
import 'package:venuewrangler_mobile/features/checklists/data/checklists_repository.dart';

class _Repo implements ChecklistsRepository {
  int businessDateCalls = 0;

  /// When set, the first lookup waits for it.
  Completer<void>? firstLookup;

  @override
  Future<String> fetchBusinessDate(String templateId) async {
    if (++businessDateCalls == 1) await firstLookup?.future;
    return '2026-12-09';
  }

  @override
  dynamic noSuchMethod(Invocation invocation) => throw UnimplementedError();
}

// testWidgets for its fake clock: tester.pump(duration) is what makes the minute timer fire.
void main() {
  testWidgets('the business date is re-checked every minute until disposed',
      (tester) async {
    final repo = _Repo();
    final container = ProviderContainer(
      overrides: [checklistsRepositoryProvider.overrideWithValue(repo)],
    );
    container.listen(checklistBusinessDateProvider('template-1'), (_, __) {});
    await tester.pump();
    expect(repo.businessDateCalls, 1);

    await tester.pump(const Duration(minutes: 1));
    expect(repo.businessDateCalls, 2);

    container.dispose();
    await tester.pump(const Duration(minutes: 5));
    expect(repo.businessDateCalls, 2);
  });

  testWidgets(
      'a lookup that finishes after the provider was disposed starts no timer',
      (tester) async {
    final repo = _Repo()..firstLookup = Completer<void>();
    final container = ProviderContainer(
      overrides: [checklistsRepositoryProvider.overrideWithValue(repo)],
    );
    container.listen(checklistBusinessDateProvider('template-1'), (_, __) {});
    await tester.pump();

    container.dispose();
    repo.firstLookup!.complete();
    await tester.pump(const Duration(minutes: 5));

    expect(repo.businessDateCalls, 1);
  });
}
