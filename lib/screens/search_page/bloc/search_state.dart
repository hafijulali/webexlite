import 'package:equatable/equatable.dart';
import 'package:webexapis/routes/search/model.dart';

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

  const SearchLoaded(
      {this.results = const [],
      this.recentSearches = const [],
      this.query = '',
      this.incomplete = false});

  @override
  List<Object> get props => [results, recentSearches, query, incomplete];
}

class SearchError extends SearchState {
  final String error;
  final String query;

  const SearchError(this.error, {this.query = ''});

  @override
  List<Object> get props => [error, query];
}
