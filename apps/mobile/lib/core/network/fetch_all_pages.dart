/// Collects every page of a range-paged query. Requests pages of [pageSize] rows through
/// `fetchPage(from, to)` (inclusive offsets, as `.range()` takes them) and stops at the first
/// short page, so nothing is silently cut off at a single page's size.
Future<List<T>> fetchAllPages<T>(
  Future<List<T>> Function(int from, int to) fetchPage, {
  int pageSize = 500,
}) async {
  assert(pageSize > 0);
  final all = <T>[];
  var offset = 0;
  while (true) {
    final page = await fetchPage(offset, offset + pageSize - 1);
    all.addAll(page);
    if (page.length < pageSize) return all;
    offset += pageSize;
  }
}
