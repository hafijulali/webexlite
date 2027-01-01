import 'package:equatable/equatable.dart';
import 'package:webexapis/routes/search/model.dart';

/// Filters already-loaded global search results without changing API queries.
class SearchFilters extends Equatable {
  const SearchFilters({this.types = const {}, this.from, this.through});

  /// Empty means all result types. Values match SearchResult.type.
  final Set<String> types;
  final DateTime? from;
  final DateTime? through;

  @override
  List<Object> get props => [types, from ?? '', through ?? ''];

  bool get isDefault => types.isEmpty && from == null && through == null;

  List<SearchResult> apply(Iterable<SearchResult> results) => results
      .where((result) =>
          (types.isEmpty || types.contains(result.type)) &&
          _matchesDate(result))
      .toList(growable: false);

  @override
  bool get stringify => true;

  bool _matchesDate(SearchResult result) {
    if (from == null && through == null) return true;
    final raw = result.data['created'] ?? result.data['updated'];
    final date =
        raw is DateTime ? raw : DateTime.tryParse(raw?.toString() ?? '');
    // Keep results whose API model has no timestamp instead of hiding them.
    if (date == null) return true;
    if (from case final start? when date.isBefore(start)) return false;
    if (through case final end? when date.isAfter(end)) return false;
    return true;
  }
}
