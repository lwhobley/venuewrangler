import '../../workforce/domain/workforce_models.dart';

final _word = RegExp(r'[\p{L}\p{M}\p{N}]+', unicode: true);

List<String> _words(String value) => _word
    .allMatches(value.toLowerCase())
    .map((match) => match.group(0)!)
    .toList(growable: false);

/// Finds whole names or first names, preferring the longest match at each
/// position. A first name shared by multiple roster members stays ambiguous.
List<({String mention, List<RosterMember> candidates})> matchReviewMentions(
  String review,
  List<RosterMember> roster,
) {
  final names = <String, Map<String, RosterMember>>{};
  var maxWords = 1;
  for (final member in roster) {
    final words = _words(member.displayName ?? '');
    if (words.isEmpty) continue;
    if (words.length > maxWords) maxWords = words.length;
    final fullName = words.join(' ');
    final candidates = <String>{
      if (words.first.length >= 2) words.first,
      if (fullName.length >= 2) fullName,
    };
    for (final name in candidates) {
      names.putIfAbsent(name, () => {})[member.userId] = member;
    }
  }

  final words = _words(review);
  final matches = <({String mention, List<RosterMember> candidates})>[];
  final seen = <String>{};
  for (var start = 0; start < words.length; start++) {
    final limit = start + maxWords;
    final last = limit < words.length ? limit : words.length;
    for (var end = last; end > start; end--) {
      final name = words.sublist(start, end).join(' ');
      final candidates = names[name];
      if (candidates == null) continue;
      if (seen.add(name)) {
        matches.add((mention: name, candidates: candidates.values.toList()));
      }
      start = end - 1;
      break;
    }
  }
  return matches;
}
