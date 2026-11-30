import 'dart:async';

import 'package:flutter_bloc/flutter_bloc.dart';
import 'package:hive_ce/hive.dart';
import 'package:webexapis/routes/search/model.dart';
import 'package:webexapis/webexapis.dart';
import 'package:webexlite/core/constants/constants.dart';
import 'package:webexlite/init.dart';

import 'search_event.dart';
import 'search_state.dart';

class SearchBloc extends Bloc<SearchEvent, SearchState> {
  final WebexApis webexApis;
  final Box<dynamic>? _search = searchDatabase;
  final Box<dynamic>? _settings = settingsDatabase;
  final int _accountGeneration = currentAccountGeneration;
  bool get _active =>
      !isClosed && _accountGeneration == currentAccountGeneration;
  int _generation = 0;
  Timer? _debounce;
  Completer<void>? _waiting;
  static const _schema = 2;

  List<String> _recentSearches() =>
      _search?.keys
          .whereType<String>()
          .where(
              (key) => !key.endsWith('_cached_at') && !key.endsWith('_schema'))
          .toList() ??
      [];

  List<SearchResult> _parse(dynamic items) => (items as List).map((item) {
        final json = Map<String, dynamic>.from(item as Map);
        return SearchResult(
            type: json['type'] as String,
            data: Map<String, dynamic>.from(json['data'] as Map));
      }).toList();

  SearchBloc({required this.webexApis}) : super(SearchInitial()) {
    on<PerformSearch>((event, emit) async {
      if (!_active) return;
      final generation = ++_generation;
      _cancelDebounce();
      final query = event.query.trim();
      bool obsolete() => !_active || generation != _generation || emit.isDone;
      if (query.isEmpty) {
        emit(SearchLoaded(recentSearches: _recentSearches()));
        return;
      }
      emit(SearchLoading(query: query));
      // Coalesce keystrokes, and invalidate older work immediately on each edit.
      final waiting = Completer<void>();
      _waiting = waiting;
      _debounce = Timer(const Duration(milliseconds: 300), () {
        if (!waiting.isCompleted) waiting.complete();
      });
      await waiting.future;
      if (obsolete()) return;

      final cacheKey = query.toLowerCase();
      final expiry = _settings?.get(Constants().cacheExpiryTimeSettingsKey,
              defaultValue: 60) as int? ??
          60;
      try {
        final cached = _search?.get(cacheKey);
        final cachedAt = _search?.get('${cacheKey}_cached_at') as int?;
        // Older searches contain unfiltered room lists. Never reuse those.
        if (_search?.get('${cacheKey}_schema') == _schema &&
            cached is List &&
            cachedAt != null &&
            DateTime.now().millisecondsSinceEpoch - cachedAt < expiry * 60000) {
          final results = _parse(cached);
          if (!obsolete()) {
            emit(SearchLoaded(
                query: query,
                results: results,
                recentSearches: _recentSearches()));
          }
          return;
        }
      } catch (_) {
        // A damaged cache is not a failed network search.
      }

      try {
        final response = await webexApis.search(query: query);
        if (obsolete()) return;
        final results = _parse(response['items']);
        final incomplete = (response['errors'] as List? ?? []).isNotEmpty;
        if (incomplete && results.isEmpty) {
          emit(
              SearchError('Could not search. Please try again.', query: query));
          return;
        }
        if (!incomplete) {
          try {
            await _search?.putAll({
              cacheKey: results.map((item) => item.toJson()).toList(),
              '${cacheKey}_cached_at': DateTime.now().millisecondsSinceEpoch,
              '${cacheKey}_schema': _schema,
            });
          } catch (_) {
            // Search results remain usable when local persistence is unavailable.
          }
        }
        if (!obsolete()) {
          emit(SearchLoaded(
              query: query,
              results: results,
              recentSearches: _recentSearches(),
              incomplete: incomplete));
        }
      } catch (_) {
        if (!obsolete()) {
          emit(
              SearchError('Could not search. Please try again.', query: query));
        }
      }
    });

    on<LoadRecentSearches>((event, emit) {
      if (!_active) return;
      if (state is SearchInitial) {
        emit(SearchLoaded(recentSearches: _recentSearches()));
      }
    });
    on<ClearRecentSearches>((event, emit) async {
      if (!_active) return;
      ++_generation;
      _cancelDebounce();
      await _search?.clear();
      if (_active && !emit.isDone) emit(const SearchLoaded());
    });
  }

  void _cancelDebounce() {
    _debounce?.cancel();
    final waiting = _waiting;
    if (waiting != null && !waiting.isCompleted) waiting.complete();
    _waiting = null;
  }

  @override
  Future<void> close() {
    ++_generation;
    _cancelDebounce();
    return super.close();
  }
}
