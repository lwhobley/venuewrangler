import 'package:flutter_test/flutter_test.dart';
import 'package:venuewrangler_mobile/features/integrations/domain/review_mentions.dart';
import 'package:venuewrangler_mobile/features/workforce/domain/workforce_models.dart';

void main() {
  const roster = [
    RosterMember(userId: '1', role: 'staff', displayName: 'Ana García'),
    RosterMember(userId: '2', role: 'staff', displayName: 'Ana Silva'),
  ];

  test('matches complete names across punctuation and prefers full names', () {
    final matches =
        matchReviewMentions('Thanks, ANA GARCÍA! Bananas too.', roster);
    expect(matches.single.candidates.single.userId, '1');
  });

  test('keeps a repeated shared first name ambiguous', () {
    final matches = matchReviewMentions('Ana helped. Thank you, Ana!', roster);
    expect(
      matches.single.candidates.map((member) => member.userId),
      ['1', '2'],
    );
  });

  test('does not match a name inside another word', () {
    expect(matchReviewMentions('Enjoyed the banana dessert.', roster), isEmpty);
  });

  test('does not index single-character first tokens as standalone names', () {
    const initialRoster = [
      RosterMember(userId: '3', role: 'staff', displayName: 'A. Smith'),
    ];
    expect(
      matchReviewMentions('We had a great dinner tonight.', initialRoster),
      isEmpty,
    );
    final fullMatches = matchReviewMentions(
      'A Smith took great care of us.',
      initialRoster,
    );
    expect(fullMatches.single.candidates.single.userId, '3');
  });
}
