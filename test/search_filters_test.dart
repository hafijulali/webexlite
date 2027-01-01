import 'package:flutter_test/flutter_test.dart';
import 'package:webexapis/routes/search/model.dart';
import 'package:webexlite/screens/search_page/search_filters.dart';

void main() {
  test('filters result types and inclusive date bounds', () {
    final results = [
      SearchResult(type: 'room', data: {'id': 'r'}),
      SearchResult(
          type: 'message',
          data: {'id': 'old', 'created': '2024-01-01T00:00:00Z'}),
      SearchResult(
          type: 'message',
          data: {'id': 'in-range', 'created': '2024-02-01T00:00:00Z'}),
      SearchResult(
          type: 'message',
          data: {'id': 'new', 'created': '2024-03-01T00:00:00Z'}),
      SearchResult(type: 'message', data: {'id': 'missing-date'}),
    ];
    final start = DateTime.utc(2024, 2, 1);
    final end = DateTime.utc(2024, 2, 1);

    final filtered = SearchFilters(
      types: const {'message'},
      from: start,
      through: end,
    ).apply(results);

    expect(filtered.map((result) => result.data['id']),
        ['in-range', 'missing-date']);
  });

  test('empty filters preserve all results', () {
    final results = [
      SearchResult(type: 'room', data: {'id': 'r'}),
      SearchResult(type: 'person', data: {'id': 'p'}),
    ];

    expect(const SearchFilters().apply(results), results);
    expect(const SearchFilters().isDefault, isTrue);
  });
}
