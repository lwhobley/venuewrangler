import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:venuewrangler_mobile/features/floor/application/floor_editor_controller.dart';
import 'package:venuewrangler_mobile/features/floor/data/floor_repository.dart';
import 'package:venuewrangler_mobile/features/floor/domain/editor_table.dart';
import 'package:venuewrangler_mobile/features/floor/domain/floor_plan.dart';
import 'package:venuewrangler_mobile/features/floor/domain/floor_table.dart';

FloorTable _live(String id, String label, {double x = 0, double y = 0}) {
  final now = DateTime(2026);
  return FloorTable(
    id: id,
    organizationId: 'org',
    venueId: 'venue',
    floorPlanId: 'plan',
    label: label,
    x: x,
    y: y,
    lastActivityAt: now,
    createdAt: now,
    updatedAt: now,
  );
}

class _RecordingRepo implements FloorRepository {
  List<EditorTable> created = [];
  List<EditorTable> updated = [];
  List<String> removed = [];

  @override
  Future<void> saveLayout({
    required String venueId,
    required String floorPlanId,
    required List<EditorTable> created,
    required List<EditorTable> updated,
    required List<String> removedIds,
    required Map<String, EditorTable> baseLayout,
  }) async {
    this.created = created;
    this.updated = updated;
    removed = removedIds;
  }

  @override
  dynamic noSuchMethod(Invocation invocation) => throw UnimplementedError();
}

FloorEditorController _controller() {
  FlutterSecureStorage.setMockInitialValues({});
  final c = FloorEditorController(userId: 'user-a');
  c.load(
    live: [_live('a', 'T1'), _live('b', 'T2', x: 200)],
    planWidth: 1000,
    planHeight: 800,
  );
  return c;
}

void main() {
  test('flags tables placed on a labelled area', () {
    FlutterSecureStorage.setMockInitialValues({});
    final c = FloorEditorController(userId: 'user-a')
      ..load(
        live: [_live('a', 'T1'), _live('b', 'T2', x: 200)],
        planWidth: 1000,
        planHeight: 800,
        labels: const [
          FloorPlanLabel(text: 'Stage', x: 0, y: 0, width: 100, height: 100),
        ],
      );

    expect(c.state.onLabelIds, {'a'});

    // Labels survive edits, and moving off the area clears the flag.
    c.moveTo('a', 400, 400);
    expect(c.state.labels, hasLength(1));
    expect(c.state.onLabelIds, isEmpty);
  });

  test('moving snaps to the grid and stays inside the plan', () {
    final c = _controller();
    c.moveTo('a', 47, 33);
    expect(c.state.tables.first.x, 40);
    expect(c.state.tables.first.y, 40);

    c.moveTo('a', -500, 5000);
    final t = c.state.tables.first;
    expect(t.x, 0);
    expect(t.y + t.height, 800);
  });

  test('snap off keeps raw coordinates', () {
    final c = _controller()..toggleSnap();
    c.moveTo('a', 47, 33);
    expect(c.state.tables.first.x, 47);
  });

  test('resize keeps the centre fixed, enforces a minimum and square shapes',
      () {
    final c = _controller();
    c.moveTo('a', 100, 100);
    final before = c.state.tables.first;
    final cx = before.x + before.width / 2;
    c.resizeTo('a', 160, 120);
    final t = c.state.tables.first;
    expect(t.x + t.width / 2, cx);
    expect(t.width, 160);

    c.resizeTo('a', 5, 5);
    expect(c.state.tables.first.width, kMinTableSize);

    c.updateProps('a', shape: 'round');
    c.resizeTo('a', 100, 60);
    expect(c.state.tables.first.width, c.state.tables.first.height);
  });

  test('rotation snaps to 15 degrees', () {
    final c = _controller();
    c.rotateTo('a', 38);
    expect(c.state.tables.first.rotation, 45);
  });

  test('undo reverts a whole gesture', () {
    final c = _controller();
    c.beginChange();
    c.moveTo('a', 100, 100);
    c.moveTo('a', 120, 140);
    c.undo();
    expect(c.state.tables.first.x, 0);
    expect(c.state.hasChanges, isFalse);
  });

  test('callbacks for a table that an undo removed mid-gesture are ignored',
      () {
    final c = _controller();
    final added =
        c.addTable(label: 'T3', shape: 'rect', capacity: 4, cx: 600, cy: 300);
    c.beginChange(); // a drag of the new table starts
    c.undo(); // back to the start of the drag
    c.undo(); // the table itself is undone while the finger is still down
    final before = c.state;
    expect(before.tables.any((t) => t.id == added.id), isFalse);

    c.moveTo(added.id, 100, 100);
    c.resizeTo(added.id, 100, 100);
    c.rotateTo(added.id, 90);
    c.updateProps(added.id, label: 'Renamed');

    expect(c.deleteTable(added.id), isNull);
    expect(c.state, same(before));
  });

  test('added tables are new, selected and flagged as changes', () {
    final c = _controller();
    final t = c.addTable(
      label: 'T3',
      shape: 'booth',
      capacity: 6,
      cx: 500,
      cy: 400,
    );
    expect(t.isNew, isTrue);
    expect(c.state.selectedId, t.id);
    expect(c.state.hasChanges, isTrue);
    expect(t.width, 140);
  });

  test('tables in use cannot be deleted', () {
    final c = _controller();
    final now = DateTime(2026);
    c.load(
      live: [
        FloorTable(
          id: 'x',
          organizationId: 'o',
          venueId: 'v',
          floorPlanId: 'p',
          label: 'T9',
          status: 'seated',
          lastActivityAt: now,
          createdAt: now,
          updatedAt: now,
        ),
      ],
      planWidth: 1000,
      planHeight: 800,
    );
    expect(c.deleteTable('x'), isNotNull);
    expect(c.state.tables, hasLength(1));
  });

  test('overlapping and duplicate-label tables are detected', () {
    final c = _controller();
    c.moveTo('b', 20, 0);
    expect(c.state.overlappingIds, {'a', 'b'});

    c.updateProps('b', label: 't1');
    expect(c.blockingIssues(), isNotEmpty);
  });

  test('publish sends only created, changed and removed tables', () async {
    final c = _controller();
    final repo = _RecordingRepo();
    c.moveTo('a', 100, 100);
    c.deleteTable('b');
    c.addTable(label: 'T3', shape: 'round', capacity: 2, cx: 600, cy: 300);

    await c.publish(repo: repo, venueId: 'venue', planId: 'plan');

    expect(repo.updated.map((t) => t.id), ['a']);
    expect(repo.removed, ['b']);
    expect(repo.created.single.label, 'T3');
    expect(
      repo.updated.single.toLayoutColumns().containsKey('status'),
      isFalse,
    );
  });

  test('drafts round-trip and drop tables deleted on the server', () async {
    final c = _controller();
    c.moveTo('a', 300, 300);
    c.addTable(label: 'T3', shape: 'rect', capacity: 4, cx: 600, cy: 300);
    await c.saveDraft('plan');
    expect(await c.hasDraft('plan'), isTrue);

    final fresh = FloorEditorController(userId: 'user-a')
      ..load(live: [_live('a', 'T1')], planWidth: 1000, planHeight: 800);
    await fresh.restoreDraft('plan');
    expect(fresh.state.tables.map((t) => t.label), ['T1', 'T3']);
    expect(fresh.state.tables.first.x, 300);

    await fresh.discardDraft('plan');
    expect(await fresh.hasDraft('plan'), isFalse);
  });

  test('restoring a draft preserves newer changes to untouched tables',
      () async {
    final editor = _controller();
    editor.moveTo('a', 300, 300);
    await editor.saveDraft('plan');

    final fresh = FloorEditorController(userId: 'user-a')
      ..load(
        live: [_live('a', 'T1'), _live('b', 'New label')],
        planWidth: 1000,
        planHeight: 800,
      );
    expect(await fresh.restoreDraft('plan'), isTrue);
    expect(fresh.state.tables.first.x, 300);
    expect(fresh.state.tables.last.label, 'New label');
  });

  test('restoring a draft rejects overlapping edits and keeps the draft',
      () async {
    final editor = _controller();
    editor.moveTo('a', 300, 300);
    await editor.saveDraft('plan');

    final fresh = FloorEditorController(userId: 'user-a')
      ..load(live: [_live('a', 'New label')], planWidth: 1000, planHeight: 800);
    await expectLater(fresh.restoreDraft('plan'), throwsStateError);
    expect(fresh.state.tables.single.label, 'New label');
    expect(await fresh.hasDraft('plan'), isTrue);
  });

  test('drafts are keyed by user so another account never restores them',
      () async {
    final c = _controller();
    c.moveTo('a', 300, 300);
    await c.saveDraft('plan');

    final other = FloorEditorController(userId: 'user-b')
      ..load(live: [_live('a', 'T1')], planWidth: 1000, planHeight: 800);

    expect(await other.hasDraft('plan'), isFalse);
    expect(await other.restoreDraft('plan'), isFalse);
    expect(other.state.tables.single.x, 0);
    expect(
      await const FlutterSecureStorage().read(key: 'floor_draft_user-a_plan'),
      isNotNull,
    );
  });

  test('without a signed-in user no draft is written or read', () async {
    FlutterSecureStorage.setMockInitialValues({});
    final c = FloorEditorController()
      ..load(live: [_live('a', 'T1')], planWidth: 1000, planHeight: 800);

    await c.saveDraft('plan');

    expect(await c.hasDraft('plan'), isFalse);
    expect(await const FlutterSecureStorage().readAll(), isEmpty);
  });

  test('a corrupt draft is discarded and the live layout is kept', () async {
    FlutterSecureStorage.setMockInitialValues(
      {'floor_draft_user-a_plan': '{"tables": [{"id": '},
    );
    final fresh = FloorEditorController(userId: 'user-a')
      ..load(live: [_live('a', 'T1')], planWidth: 1000, planHeight: 800);

    final restored = await fresh.restoreDraft('plan');

    expect(restored, isFalse);
    expect(fresh.state.tables.map((t) => t.label), ['T1']);
    expect(await fresh.hasDraft('plan'), isFalse);
  });

  test('a draft in an old schema is discarded instead of breaking the editor',
      () async {
    FlutterSecureStorage.setMockInitialValues(
      {'floor_draft_user-a_plan': '{"tables": [{"legacy_field": true}]}'},
    );
    final fresh = FloorEditorController(userId: 'user-a')
      ..load(live: [_live('a', 'T1')], planWidth: 1000, planHeight: 800);

    expect(await fresh.restoreDraft('plan'), isFalse);
    expect(fresh.state.tables.map((t) => t.label), ['T1']);
    expect(await fresh.hasDraft('plan'), isFalse);
  });
}
