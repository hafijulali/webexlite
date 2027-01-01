import 'package:equatable/equatable.dart';
import '../search_filters.dart';

abstract class SearchEvent extends Equatable {
  const SearchEvent();

  @override
  List<Object> get props => [];
}

class PerformSearch extends SearchEvent {
  final String query;

  final Future<void> Function()? beforeRequest;

  final bool findExactRoom;

  const PerformSearch(this.query,
      {this.beforeRequest, this.findExactRoom = false});

  @override
  List<Object> get props => [query, findExactRoom];
}

class UpdateSearchFilters extends SearchEvent {
  const UpdateSearchFilters(this.filters);

  final SearchFilters filters;

  @override
  List<Object> get props =>
      [filters.types, filters.from ?? '', filters.through ?? ''];
}

class LoadRecentSearches extends SearchEvent {
  const LoadRecentSearches();
}

class LoadMoreSearchResults extends SearchEvent {
  const LoadMoreSearchResults();
}

class RevealMoreLocalSearchResults extends SearchEvent {
  const RevealMoreLocalSearchResults();
}

class ClearRecentSearches extends SearchEvent {
  const ClearRecentSearches();
}
