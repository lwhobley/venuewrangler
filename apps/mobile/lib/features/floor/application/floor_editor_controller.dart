import 'dart:convert';
import 'dart:math' as math;

import 'package:flutter/foundation.dart' show debugPrint;
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_secure_storage/flutter_secure_storage.dart';

import '../../../core/auth/auth_providers.dart';
import '../../../core/storage/app_secure_storage.dart';
import '../../../core/storage/secure_session_storage.dart';
import '../data/floor_repository.dart';
import '../domain/editor_table.dart';
import '../domain/floor_plan.dart';
import '../domain/floor_table.dart';

/// Layout snap step, in plan units. The blueprint grid is drawn at the same pitch.
const double kGridUnit = 20;
const double kMinTableSize = 40;

class FloorEditorState {
  const FloorEditorState({
    this.tables = const [],
    this.selectedId,
    this.snap = true,
    this.history = const [],
    this.published = const {},
    this.planWidth = 1000,
    this.planHeight = 800,
    this.saving = false,
    this.labels = const [],
  });

  final List<EditorTable> tables;
  final String? selectedId;
  final bool snap;
  final List<List<EditorTable>> history;
  final Map<String, EditorTable> published;
  final double planWidth;
  final double planHeight;
  final bool saving;

  /// The plan's non-seatable labelled areas (stage, bars, ...). Read-only here; used to warn
  /// about tables placed on top of them.
  final List<FloorPlanLabel> labels;

  EditorTable? get selected {
    for (final t in tables) {
      if (t.id == selectedId) return t;
    }
    return null;
  }

  bool get canUndo => history.isNotEmpty;

  /// Differs from what's live (new, moved, edited or removed tables).
  bool get hasChanges {
    if (tables.length != published.length) return true;
    for (final t in tables) {
      final p = published[t.id];
      if (p == null || !p.sameLayoutAs(t)) return true;
    }
    return false;
  }

  Set<String> get overlappingIds {
    final ids = <String>{};
    for (var i = 0; i < tables.length; i++) {
      for (var j = i + 1; j < tables.length; j++) {
        if (tables[i].overlaps(tables[j])) {
          ids
            ..add(tables[i].id)
            ..add(tables[j].id);
        }
      }
    }
    return ids;
  }

  /// Tables whose footprint overlaps a labelled area such as the stage or a bar.
  Set<String> get onLabelIds {
    final ids = <String>{};
    for (final t in tables) {
      final b = t.bounds;
      for (final l in labels) {
        if (b.left < l.x + l.width &&
            b.right > l.x &&
            b.top < l.y + l.height &&
            b.bottom > l.y) {
          ids.add(t.id);
          break;
        }
      }
    }
    return ids;
  }

  FloorEditorState copyWith({
    List<EditorTable>? tables,
    String? selectedId,
    bool clearSelection = false,
    bool? snap,
    List<List<EditorTable>>? history,
    Map<String, EditorTable>? published,
    double? planWidth,
    double? planHeight,
    bool? saving,
  }) =>
      FloorEditorState(
        tables: tables ?? this.tables,
        selectedId: clearSelection ? null : (selectedId ?? this.selectedId),
        snap: snap ?? this.snap,
        history: history ?? this.history,
        published: published ?? this.published,
        planWidth: planWidth ?? this.planWidth,
        planHeight: planHeight ?? this.planHeight,
        saving: saving ?? this.saving,
        labels: labels,
      );
}

class FloorEditorController extends StateNotifier<FloorEditorState> {
  FloorEditorController({FlutterSecureStorage? storage, String? userId})
      : _storage = storage ?? const AppSecureStorage(),
        _userId = userId,
        super(const FloorEditorState());

  final FlutterSecureStorage _storage;

  /// Owner of any local draft. Drafts are keyed by user as well as plan so one account's
  /// unpublished layout is never restored for the next account on a shared device; with no
  /// signed-in user there is nowhere safe to keep one.
  final String? _userId;
  int _newCounter = 0;

  static const _maxHistory = 50;

  double _snap(double v) =>
      state.snap ? (v / kGridUnit).round() * kGridUnit : v;

  void load({
    required List<FloorTable> live,
    required double planWidth,
    required double planHeight,
    List<FloorPlanLabel> labels = const [],
  }) {
    final tables = live.map(EditorTable.fromFloorTable).toList();
    state = FloorEditorState(
      tables: tables,
      published: {for (final t in tables) t.id: t},
      planWidth: planWidth,
      planHeight: planHeight,
      labels: labels,
    );
  }

  // ---- history -------------------------------------------------------------

  /// Call once at the start of a drag/resize/rotate gesture so the whole gesture undoes at once.
  void beginChange() {
    final h = [...state.history, state.tables];
    state = state.copyWith(
      history: h.length > _maxHistory ? h.sublist(h.length - _maxHistory) : h,
    );
  }

  void undo() {
    if (!state.canUndo) return;
    final h = [...state.history];
    final prev = h.removeLast();
    final stillSelected = prev.any((t) => t.id == state.selectedId);
    state = state.copyWith(
      tables: prev,
      history: h,
      clearSelection: !stillSelected,
    );
  }

  // ---- selection & mode ----------------------------------------------------

  void select(String? id) => state = id == null
      ? state.copyWith(clearSelection: true)
      : state.copyWith(selectedId: id);

  void toggleSnap() => state = state.copyWith(snap: !state.snap);

  // ---- editing -------------------------------------------------------------

  EditorTable _clamp(EditorTable t) {
    final b = t.bounds;
    var dx = 0.0;
    var dy = 0.0;
    if (b.left < 0) dx = -b.left;
    if (b.right > state.planWidth) dx = state.planWidth - b.right;
    if (b.top < 0) dy = -b.top;
    if (b.bottom > state.planHeight) dy = state.planHeight - b.bottom;
    return (dx == 0 && dy == 0) ? t : t.copyWith(x: t.x + dx, y: t.y + dy);
  }

  void _replace(EditorTable updated) {
    state = state.copyWith(
      tables: [
        for (final t in state.tables) t.id == updated.id ? updated : t,
      ],
    );
  }

  /// The table with [id], or null once it is gone: a drag, resize or edit that started before
  /// an undo, delete or reload removed the table can still deliver its last callbacks.
  EditorTable? _table(String id) =>
      state.tables.where((t) => t.id == id).firstOrNull;

  /// Moves a table's top-left to [x],[y] (snapped, kept inside the plan).
  void moveTo(String id, double x, double y) {
    final t = _table(id);
    if (t == null) return;
    _replace(_clamp(t.copyWith(x: _snap(x), y: _snap(y))));
  }

  void resizeTo(String id, double width, double height) {
    final t = _table(id);
    if (t == null) return;
    final square = t.shape == 'round' || t.shape == 'square';
    var w = math.max(kMinTableSize, _snap(width));
    var h = math.max(kMinTableSize, _snap(height));
    if (square) w = h = math.max(w, h);
    // Resize about the centre so rotated tables don't swing while a handle is dragged.
    final cx = t.x + t.width / 2;
    final cy = t.y + t.height / 2;
    _replace(
      _clamp(t.copyWith(x: cx - w / 2, y: cy - h / 2, width: w, height: h)),
    );
  }

  void rotateTo(String id, double degrees) {
    final t = _table(id);
    if (t == null) return;
    var d = degrees % 360;
    if (d < 0) d += 360;
    if (state.snap) d = ((d / 15).round() * 15) % 360;
    _replace(_clamp(t.copyWith(rotation: d)));
  }

  void updateProps(
    String id, {
    String? label,
    String? shape,
    int? capacity,
    String? section,
  }) {
    final t = _table(id);
    if (t == null) return;
    beginChange();
    var updated = t.copyWith(
      label: label,
      shape: shape,
      capacity: capacity,
      section: section,
    );
    if (shape == 'round' || shape == 'square') {
      final side = math.max(updated.width, updated.height);
      updated = updated.copyWith(width: side, height: side);
    }
    _replace(_clamp(updated));
  }

  String nextLabel() {
    final used = state.tables.map((t) => t.label).toSet();
    var n = state.tables.length + 1;
    while (used.contains('T$n')) {
      n++;
    }
    return 'T$n';
  }

  /// Adds a table centred on ([cx],[cy]) and selects it.
  EditorTable addTable({
    required String label,
    required String shape,
    required int capacity,
    String section = 'main',
    required double cx,
    required double cy,
  }) {
    beginChange();
    final (w, h) = switch (shape) {
      'round' => (80.0, 80.0),
      'square' => (80.0, 80.0),
      'booth' => (140.0, 60.0),
      _ => (120.0, 80.0),
    };
    final created = _clamp(
      EditorTable(
        id: '${EditorTable.newPrefix}${_newCounter++}',
        label: label,
        shape: shape,
        capacity: capacity,
        x: _snap(cx - w / 2),
        y: _snap(cy - h / 2),
        width: w,
        height: h,
        section: section,
      ),
    );
    state = state.copyWith(
      tables: [...state.tables, created],
      selectedId: created.id,
    );
    return created;
  }

  /// Returns an error message if the table can't be removed, otherwise removes it.
  String? deleteTable(String id) {
    final t = _table(id);
    if (t == null) return null;
    if (t.status != 'available' && !t.isNew) {
      return '${t.label} is in use (${t.status.replaceAll('_', ' ')}). '
          'Clear it first.';
    }
    beginChange();
    state = state.copyWith(
      tables: [
        for (final x in state.tables)
          if (x.id != id) x,
      ],
      clearSelection: true,
    );
    return null;
  }

  // ---- validation ----------------------------------------------------------

  /// Problems that must be fixed before publishing.
  List<String> blockingIssues() {
    final issues = <String>[];
    final seen = <String>{};
    for (final t in state.tables) {
      final key = t.label.trim().toLowerCase();
      if (key.isEmpty) issues.add('A table has no label.');
      if (!seen.add(key)) issues.add('Duplicate label "${t.label}".');
    }
    return issues;
  }

  // ---- drafts (local, per floor plan) -------------------------------------

  String? _draftKey(String planId) =>
      _userId == null ? null : '$floorDraftStorageKeyPrefix${_userId}_$planId';

  Future<void> saveDraft(String planId) async {
    final key = _draftKey(planId);
    if (key == null) return;
    await _storage.write(
      key: key,
      value: jsonEncode({
        'tables': [for (final t in state.tables) t.toJson()],
        'base': [for (final t in state.published.values) t.toJson()],
      }),
    );
  }

  Future<bool> hasDraft(String planId) async {
    final key = _draftKey(planId);
    if (key == null) return false;
    try {
      return (await _storage.read(key: key)) != null;
    } catch (_) {
      return false;
    }
  }

  /// Restores the saved draft for [planId] over the live layout. Returns false when there was no
  /// draft or it could not be read (corrupt, or written by an older schema): the unusable draft
  /// is then deleted and the editor keeps the live layout, so it still opens normally.
  Future<bool> restoreDraft(String planId) async {
    final key = _draftKey(planId);
    if (key == null) return false;
    final String? raw;
    try {
      raw = await _storage.read(key: key);
    } catch (error) {
      debugPrint('Floor draft could not be read: $error');
      return false;
    }
    if (raw == null) return false;
    try {
      final restored = _restoredTables(raw);
      for (final table in restored.where((table) => table.isNew)) {
        final n =
            int.tryParse(table.id.substring(EditorTable.newPrefix.length)) ?? 0;
        _newCounter = math.max(_newCounter, n + 1);
      }
      state = state.copyWith(
        tables: restored,
        history: const [],
        clearSelection: true,
      );
      return true;
    } catch (error) {
      if (error is StateError) rethrow;
      debugPrint('Floor draft is unusable and was discarded: $error');
      try {
        await discardDraft(planId);
      } catch (deleteError) {
        debugPrint('Floor draft could not be deleted: $deleteError');
      }
      return false;
    }
  }

  /// Parses [raw] and merges it with the live layout. Throws on any malformed draft.
  List<EditorTable> _restoredTables(String raw) {
    final decoded = jsonDecode(raw);
    final draft = decoded is List ? {'tables': decoded} : decoded as Map;
    final saved = (draft['tables'] as List)
        .map((e) => EditorTable.fromJson(Map<String, dynamic>.from(e as Map)))
        .toList();
    final live = state.published;
    final baseRows = draft['base'] as List?;
    if (baseRows == null) {
      throw StateError(
        'This older draft cannot be safely merged with the live layout.',
      );
    }
    final base = {
      for (final row in baseRows)
        (row as Map)['id'] as String:
            EditorTable.fromJson(Map<String, dynamic>.from(row)),
    };
    final savedById = {for (final table in saved) table.id: table};
    final result = {...live};
    for (final original in base.values) {
      final proposed = savedById[original.id];
      if (proposed != null && proposed.sameLayoutAs(original)) continue;
      final current = live[original.id];
      if (current == null && proposed == null) continue;
      if (current == null || !current.sameLayoutAs(original)) {
        throw StateError(
          'The live layout changed while you had a draft. Discard the draft or ask a manager to reconcile the changes.',
        );
      }
      if (proposed == null) {
        result.remove(original.id);
      } else {
        result[original.id] = proposed;
      }
    }
    return [...result.values, ...saved.where((table) => table.isNew)];
  }

  Future<void> discardDraft(String planId) async {
    final key = _draftKey(planId);
    if (key == null) return;
    await _storage.delete(key: key);
  }

  // ---- publish -------------------------------------------------------------

  /// Writes the layout to the live floor plan. Only geometry/label columns are sent, so live
  /// status and seating are never overwritten.
  Future<void> publish({
    required FloorRepository repo,
    required String venueId,
    required String planId,
  }) async {
    state = state.copyWith(saving: true);
    try {
      final removed = [
        for (final id in state.published.keys)
          if (!state.tables.any((t) => t.id == id)) id,
      ];
      await repo.saveLayout(
        venueId: venueId,
        floorPlanId: planId,
        created: [
          for (final t in state.tables)
            if (t.isNew) t,
        ],
        updated: [
          for (final t in state.tables)
            if (!t.isNew && !(state.published[t.id]?.sameLayoutAs(t) ?? false))
              t,
        ],
        removedIds: removed,
        baseLayout: state.published,
      );
    } finally {
      state = state.copyWith(saving: false);
    }
    // The layout is live once saveLayout commits. Failing to delete the local draft afterwards
    // must not be reported as a failed publish ("Nothing was changed"), so it is only logged.
    try {
      await discardDraft(planId);
    } catch (error) {
      debugPrint('Floor draft cleanup failed after publish: $error');
    }
  }
}

final floorEditorProvider =
    StateNotifierProvider.autoDispose<FloorEditorController, FloorEditorState>(
  (ref) => FloorEditorController(userId: ref.watch(currentUserIdProvider)),
);
