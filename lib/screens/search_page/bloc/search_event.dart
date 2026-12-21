import 'package:equatable/equatable.dart';

abstract class SearchEvent extends Equatable {
  const SearchEvent();

  @override
  List<Object> get props => [];
}

class PerformSearch extends SearchEvent {
  final String query;

  final Future<void> Function()? beforeRequest;

  const PerformSearch(this.query, {this.beforeRequest});

  @override
  List<Object> get props => [query];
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
