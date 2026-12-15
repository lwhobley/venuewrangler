/// Reads every row of a query, one page at a time.
///
/// The API caps a single response (1,000 rows), so a select without a range silently drops
/// everything past the cap. [page] must run the query with `.range(from, to)` and a stable
/// order (add a unique tie-breaker such as `id`), or rows can repeat or go missing between
/// pages.
Future<List<Map<String, dynamic>>> fetchAllRows(
  Future<List<Map<String, dynamic>>> Function(int from, int to) page, {
  int pageSize = 500,
}) async {
  final rows = <Map<String, dynamic>>[];
  for (var from = 0;; from += pageSize) {
    final batch = await page(from, from + pageSize - 1);
    rows.addAll(batch);
    if (batch.length < pageSize) return rows;
  }
}
