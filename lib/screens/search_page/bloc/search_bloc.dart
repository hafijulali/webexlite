import 'dart:async';

import 'package:flutter_bloc/flutter_bloc.dart';
import 'package:hive_ce/hive.dart';
import 'package:webexapis/webexapis.dart';
import 'package:webexlite/init.dart';
import 'package:webexlite/core/services/history_storage.dart';

import '../search_session.dart';
import 'search_event.dart';
import 'search_state.dart';

class SearchBloc extends Bloc<SearchEvent, SearchState> {
  final WebexApis webexApis;
  final Box<dynamic>? _search = searchDatabase;
  final Box<dynamic>? _rooms = roomsDatabase;
  final Box<dynamic>? _people = peopleDatabase;
  final Box<dynamic>? _messages = messagesDatabase;
  final _messagesHistory = messagesHistory;
  final int _accountGeneration = currentAccountGeneration;
  bool get _active =>
      !isClosed && _accountGeneration == currentAccountGeneration;
  int _generation = 0;
  int _limit = 10;
  Timer? _debounce;
  Completer<void>? _waiting;
  SearchSession? _session;

  List<String> _recentSearches() {
    try {
      return _search?.keys
              .whereType<String>()
              .where((key) =>
                  !key.endsWith('_cached_at') && !key.endsWith('_schema'))
              .toList() ??
          [];
    } catch (_) {
      return [];
    }
  }

  SearchBloc({required this.webexApis}) : super(SearchInitial()) {
    on<PerformSearch>((event, emit) async {
      if (!_active) return;
      final generation = ++_generation;
      _cancelDebounce();
      _session = null;
      final query = event.query.trim();
      bool current() => _active && generation == _generation;
      if (query.isEmpty) {
        emit(SearchLoaded(recentSearches: _recentSearches()));
        return;
      }
      _limit = 10;
      final session = SearchSession(webexApis, query,
          isCurrent: current,
          rooms: _rooms,
          people: _people,
          messages: _messages,
          searches: _search);
      _session = session;
      void publish() {
        if (current() && !emit.isDone) {
          _publish(session, emit, refreshing: true);
        }
      }

      publish();
      final waiting = Completer<void>();
      _waiting = waiting;
      _debounce = Timer(const Duration(milliseconds: 300), () {
        if (!waiting.isCompleted) waiting.complete();
      });
      await waiting.future;
      if (!current()) return;
      final history = _messagesHistory;
      await Future.wait([
        session.refresh(publish),
        if (_messages == null && history != null)
          session.loadCachedMessages(history.values(), publish),
      ]);
      if (!current() || emit.isDone) return;
      _publish(session, emit);
      await _cache(session, current);
    });
    on<LoadMoreSearchResults>((event, emit) async {
      final session = _session;
      if (!_active ||
          session == null ||
          session.loading ||
          _debounce?.isActive == true) {
        return;
      }
      final generation = _generation;
      bool current() => _active && generation == _generation && !emit.isDone;
      _limit =
          (state is SearchLoaded ? (state as SearchLoaded).results.length : 0) +
              10;
      _publish(session, emit);
      // Buffered matches are revealed before another bounded network batch.
      if (session.results.length >= _limit || !session.hasMore) return;
      await session.refresh(() {
        if (current()) _publish(session, emit);
      });
      if (current()) {
        _publish(session, emit);
        await _cache(session, current);
      }
    });
    on<LoadRecentSearches>((event, emit) {
      if (_active && state is SearchInitial) {
        emit(SearchLoaded(recentSearches: _recentSearches()));
      }
    });
    on<ClearRecentSearches>((event, emit) async {
      if (!_active) return;
      ++_generation;
      _session = null;
      _cancelDebounce();
      await _search?.clear();
      if (_active && !emit.isDone) emit(const SearchLoaded());
    });
  }

  void _publish(SearchSession session, Emitter<SearchState> emit,
      {bool refreshing = false}) {
    emit(SearchLoaded(
        query: session.query,
        results: session.results.take(_limit).toList(),
        recentSearches: _recentSearches(),
        incomplete: session.incomplete,
        isRefreshing: refreshing || session.loading,
        hasMore: session.results.length > _limit || session.hasMore));
  }

  Future<void> _cache(SearchSession session, bool Function() current) async {
    if (!current() || session.incomplete) return;
    try {
      final cache = _search;
      if (cache == null) return;
      await HistoryCache(() async => cache, isCurrent: current).putRows(
          session.query.toLowerCase(),
          session.results.take(100),
          (result) => result.toJson(), {
        '${session.query.toLowerCase()}_schema': 3,
        '${session.query.toLowerCase()}_cached_at':
            DateTime.now().millisecondsSinceEpoch,
      });
    } catch (_) {/* Persistence must not hide usable results. */}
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
