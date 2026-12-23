import 'inventory_v2.dart';

/// How full one open bottle is, as a whole percent of a full bottle.
class OpenBottle {
  const OpenBottle({
    required this.percent,
    this.fromPhoto = false,
    this.suggested,
  });

  final int percent;

  /// True when a photo reading was made for this bottle, even if a person corrected it.
  final bool fromPhoto;

  /// What the photo reading suggested, kept beside the confirmed [percent] so readings can be
  /// checked for accuracy later. Null when it could not tell.
  final int? suggested;

  OpenBottle withPercent(int value) =>
      OpenBottle(percent: value, fromPhoto: fromPhoto, suggested: suggested);

  Map<String, dynamic> toJson() => {
        'percent': percent,
        'source': fromPhoto ? 'photo' : 'manual',
        'suggested': suggested,
      };

  @override
  bool operator ==(Object other) =>
      other is OpenBottle &&
      other.percent == percent &&
      other.fromPhoto == fromPhoto &&
      other.suggested == suggested;

  @override
  int get hashCode => Object.hash(percent, fromPhoto, suggested);
}

/// A count of one product at one location: sealed bottles plus each open one.
class BottleCount {
  const BottleCount({this.sealed = 0, this.open = const []});

  final int sealed;
  final List<OpenBottle> open;

  /// Reads the saved breakdown; null when there is none or it is not one we understand.
  static BottleCount? fromJson(Object? json) {
    if (json is! Map) return null;
    final sealed = _whole(json['sealed']), open = json['open'];
    if (sealed == null || open is! List) return null;
    final bottles = <OpenBottle>[];
    for (final bottle in open) {
      if (bottle is! Map) return null;
      final percent = _whole(bottle['percent']),
          suggested = bottle['suggested'];
      if (percent == null) return null;
      bottles.add(
        OpenBottle(
          percent: percent,
          fromPhoto: bottle['source'] == 'photo',
          suggested: suggested is num ? suggested.round() : null,
        ),
      );
    }
    return BottleCount(sealed: sealed, open: bottles);
  }

  /// JSON numbers can arrive as 60 or 60.0; only a whole one is a count or a percent.
  static int? _whole(Object? value) =>
      value is num && value == value.truncate() ? value.toInt() : null;

  /// A starting point for a count that was typed as one number: 2.5 is two sealed bottles and
  /// one that is half full.
  factory BottleCount.fromQuantity(String quantity) {
    final BigInt units;
    try {
      units = inventoryDecimal(quantity.trim().isEmpty ? '0' : quantity.trim());
    } on FormatException {
      return const BottleCount();
    }
    if (units <= BigInt.zero) return const BottleCount();
    final whole = units ~/ BigInt.from(10000);
    final percent = ((units % BigInt.from(10000)).toInt() / 100).round();
    return BottleCount(
      sealed: whole.toInt() + (percent == 100 ? 1 : 0),
      open: [
        if (percent > 0 && percent < 100) OpenBottle(percent: percent),
      ],
    );
  }

  /// Sealed plus open, in the exact decimal form counts are saved in.
  String get quantity => inventoryQuantity(
        BigInt.from(sealed) * BigInt.from(10000) +
            BigInt.from(open.fold<int>(0, (sum, b) => sum + b.percent) * 100),
      );

  String get summary => [
        '$sealed sealed',
        if (open.isNotEmpty)
          '${open.length} open (${open.map((b) => '${b.percent}%').join(', ')})',
      ].join(' + ');

  Map<String, dynamic> toJson() => {
        'sealed': sealed,
        'open': [for (final bottle in open) bottle.toJson()],
      };

  @override
  bool operator ==(Object other) =>
      other is BottleCount &&
      other.sealed == sealed &&
      other.open.length == open.length &&
      Iterable<int>.generate(open.length)
          .every((i) => other.open[i] == open[i]);

  @override
  int get hashCode => Object.hash(sealed, Object.hashAll(open));
}

/// Units where one counted unit is one bottle. Anything else, including custom units nobody has
/// thought of yet, keeps the plain number field: "0 sealed + 50%" of a mL or a case would be a
/// wrong count.
final _singleBottle = RegExp(
  r'^(each|ea|count|ct|units?|bottles?|btls?)\.?$',
  caseSensitive: false,
);

/// Whether a count row can be counted bottle by bottle.
bool countsInBottles(InventoryCountLine line, InventorySnapshot? snapshot) {
  final item = line.itemId == null ? null : snapshot?.item(line.itemId!);
  if (item == null || !_singleBottle.hasMatch(line.unit.trim())) return false;
  return !const {'Food', 'Non-Food'}.contains(snapshot!.group(item));
}
