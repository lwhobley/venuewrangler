import 'package:flutter_test/flutter_test.dart';
import 'package:venuewrangler_mobile/core/network/paged_rows.dart';

void main() {
  List<Map<String, dynamic>> rows(int count) => [
        for (var i = 0; i < count; i++) {'id': i},
      ];

  test('reads past a single page until a short page ends the query', () async {
    final all = rows(7);
    final ranges = <(int, int)>[];

    final result = await fetchAllRows(
      (from, to) async {
        ranges.add((from, to));
        return all.skip(from).take(to - from + 1).toList();
      },
      pageSize: 3,
    );

    expect(result, all);
    expect(ranges, [(0, 2), (3, 5), (6, 8)]);
  });

  test('an exact multiple of the page size asks once more and stops', () async {
    final all = rows(6);
    var calls = 0;

    final result = await fetchAllRows(
      (from, to) async {
        calls++;
        return all.skip(from).take(to - from + 1).toList();
      },
      pageSize: 3,
    );

    expect(result, all);
    expect(calls, 3);
  });

  test('an empty result is one request', () async {
    var calls = 0;

    final result = await fetchAllRows((from, to) async {
      calls++;
      return [];
    });

    expect(result, isEmpty);
    expect(calls, 1);
  });
}
