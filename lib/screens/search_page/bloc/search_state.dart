import 'package:equatable/equatable.dart';
import 'package:webexapis/routes/search/model.dart';
import '../search_filters.dart';

abstract class SearchState extends Equatable {
  const SearchState();

  @override
  List<Object> get props => [];
}

class SearchInitial extends SearchState {}

class SearchLoading extends SearchState {
  final String query;
  const SearchLoading({this.query = ''});
  @override
  List<Object> get props => [query];
}

class SearchLoaded extends SearchState {
  final List<SearchResult> results;
  final List<String> recentSearches;
  final String query;
  final bool incomplete;
  final bool isRefreshing;
  final bool isLoadingMore;
  final bool hasMore;
  final bool hasLocalOverflow;
  final bool hasWebexResults;
  final SearchFilters filters;
  final List<SearchResult> unfilteredResults;

  const SearchLoaded(
      {this.results = const [],
      this.recentSearches = const [],
      this.query = '',
      this.incomplete = false,
      this.isRefreshing = false,
      this.isLoadingMore = false,
      this.hasMore = false,
      this.hasLocalOverflow = false,
      this.hasWebexResults = false,
      this.filters = const SearchFilters(),
      this.unfilteredResults = const []});

  @override
  List<Object> get props => [
        results,
        recentSearches,
        query,
        incomplete,
        isRefreshing,
        isLoadingMore,
        hasMore,
        hasLocalOverflow,
        hasWebexResults,
        filters,
        unfilteredResults,
      ];
}

class SearchError extends SearchState {
  final String error;
  final String query;

  const SearchError(this.error, {this.query = ''});

  @override
  List<Object> get props => [error, query];
}
