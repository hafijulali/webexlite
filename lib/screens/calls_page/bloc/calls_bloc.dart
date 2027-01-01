import 'dart:async';

import 'package:webexlite/core/services/automatic_database_recovery.dart';
import 'package:flutter_bloc/flutter_bloc.dart';
import 'package:hive_ce/hive.dart';
import 'package:intl/intl.dart';
import 'package:webexapis/core/apiexception.dart';
import 'package:webexapis/routes/calls/api.dart';
import 'package:webexapis/routes/calls/model.dart';
import 'package:webexapis/webexapis.dart';
import 'package:webexlite/init.dart';
import '../../../core/services/cache_strategy.dart';
import '../../../core/services/history_snapshot_pages.dart';

import 'calls_event.dart';
import 'calls_state.dart';

class CallsBloc extends Bloc<CallsEvent, CallsState> {
  final WebexApis webexApis;
  final CacheStrategy cacheStrategy;
  final _calls = callsHistory;
  late final _pages = HistorySnapshotPages(_calls, 'calls');
  HistorySnapshotIndex? _index;
  Iterable<dynamic> _rawTail = const [];
  int _nextSavedPage = 0;
  bool get _hasSavedPage =>
      _rawTail.isNotEmpty || _nextSavedPage < (_index?.keys.length ?? 0);
  final _eagerCalls = callsDatabase;
  final Box<dynamic>? _settings = settingsDatabase;
  final int _accountGeneration = currentAccountGeneration;
  final WebexApis? _publishedApi = activeWebexApi.value;
  bool _closing = false;
  bool _visible = false;

  void setVisible(bool visible) => _visible = visible;
  bool get _active =>
      !_closing &&
      !isClosed &&
      !databaseRestoreInProgress.value &&
      !databaseRestoreNeedsRecovery &&
      databaseRecovery?.requested != true &&
      _accountGeneration == currentAccountGeneration &&
      identical(_eagerCalls, callsDatabase) &&
      identical(_publishedApi, activeWebexApi.value) &&
      (_publishedApi == null || identical(_publishedApi, webexApis));
  Timer? _timer;
  int _generation = 0;
  bool _loading = false;
  bool _requestStarted = false;
  int? _fetchedAt;
  Completer<bool>? _loadFinished;
  Completer<void>? _pullRefresh;

  /// Completes after the actual refresh (including persistence), not cache emit.
  Future<void> refresh() {
    if (!_active) return Future<void>.value();
    if (_pullRefresh != null) return _pullRefresh!.future;
    final completion = Completer<void>();
    _pullRefresh = completion;
    add(LoadCalls(forceRefresh: true, completion: completion));
    return completion.future;
  }

  CallsBloc({
    required this.webexApis,
    this.cacheStrategy = CacheStrategy.mid,
  }) : super(CallsInitial()) {
    if (cacheStrategy.maxAge(settings: _settings) case final interval?) {
      _timer = Timer.periodic(interval, (_) {
        if (!_active || !_visible) return;
        add(const LoadCalls(onlyWhileVisible: true));
      });
    }

    on<LoadCalls>((event, emit) => _completeRefresh(event, () async {
          bool wantsLoad() => !event.onlyWhileVisible || _visible;
          if (!_active || !wantsLoad()) return;
          while (_loading) {
            if (!event.forceRefresh ||
                (_requestStarted && event.completion == null)) {
              return;
            }
            // A cache-only load cannot satisfy a manual refresh.
            if (await _loadFinished!.future || !_active || !wantsLoad()) return;
          }
          var generation = _generation;
          CallsLoaded? previous =
              state is CallsLoaded ? state as CallsLoaded : null;
          _loading = true;
          _loadFinished = Completer<bool>();
          _requestStarted = false;
          try {
            if (previous == null) {
              try {
                _index = null;
                _rawTail = const [];
                _nextSavedPage = 0;
                List<Call>? cachedCalls;
                int? cachedAt;
                try {
                  final index = await _pages.readIndex();
                  if (!_active || !wantsLoad()) return;
                  final timestamp = index?.metadata['fetchedAt'];
                  if (index != null && timestamp is int) {
                    final head = index.keys.isEmpty
                        ? const []
                        : await _pages.readPage(index, 0);
                    if (!_active || emit.isDone || generation != _generation) {
                      return;
                    }
                    if (head != null &&
                        (index.keys.isEmpty || head.isNotEmpty)) {
                      cachedCalls = _parseCalls(head);
                      cachedAt = timestamp;
                      _index = index;
                      _nextSavedPage = 1;
                    }
                  }
                } catch (_) {
                  // The paged head is unusable. Try the retained snapshot.
                }
                if (!_active || emit.isDone || generation != _generation) {
                  return;
                }
                if (cachedCalls == null) {
                  cachedAt = await _calls?.read('calls_cached_at') as int?;
                  if (await _calls?.read('calls_history_schema') == 1 &&
                      cachedAt != null) {
                    if (!_active || !wantsLoad()) return;
                    final legacy = await _calls?.read('calls');
                    if (legacy is List) {
                      cachedCalls = _parseCalls(
                          legacy.take(HistorySnapshotPages.pageSize).toList());
                      _rawTail = legacy.skip(HistorySnapshotPages.pageSize);
                    }
                  }
                }
                if (!_active || emit.isDone || generation != _generation) {
                  return;
                }
                if (cachedCalls != null && cachedAt != null) {
                  previous =
                      CallsLoaded(calls: cachedCalls, hasMore: _hasSavedPage);
                  _fetchedAt = cachedAt;
                }
              } catch (e, st) {
                logger?.error('Failed to read call history cache',
                    source: 'CallsBloc', stackTrace: st);
              }
            }
            if (!_active ||
                emit.isDone ||
                generation != _generation ||
                !wantsLoad()) {
              return;
            }
            final stale = !cacheStrategy.isFresh(_fetchedAt,
                now: DateTime.now(), settings: _settings);
            if (previous != null && !stale && !event.forceRefresh) {
              if (!identical(previous, state)) emit(previous);
              await event.beforeRequest?.call();
              return;
            }
            generation = ++_generation;
            emit(previous?.copyWith(
                    isRefreshing: true, isLoadingMore: false, isStale: stale) ??
                (event.beforeRequest != null
                    ? const CallsLoaded(
                        calls: [], hasMore: false, isRefreshing: true)
                    : CallsLoading()));
            if (event.beforeRequest case final frame?) await frame();
            if (!_active || emit.isDone || generation != _generation) return;
            bool stopForHiddenTab() {
              if (wantsLoad()) return false;
              emit(previous?.copyWith(
                      isRefreshing: false, isLoadingMore: false) ??
                  CallsInitial());
              return true;
            }

            if (stopForHiddenTab()) return;
            _requestStarted = true;
            final response = await webexApis.getCalls();
            if (!_active || emit.isDone || generation != _generation) return;
            if (stopForHiddenTab()) return;
            final items = response['items'];
            if (items is! List) {
              throw const FormatException('Missing call history records');
            }
            final ordered = _orderCallRecords(items);
            final calls = _parseCalls(
                ordered.take(HistorySnapshotPages.pageSize).toList());
            _fetchedAt = DateTime.now().millisecondsSinceEpoch;
            String? persistenceError;
            try {
              _index = _calls == null
                  ? null
                  : await _pages.write(
                      ordered.map(_storedCallRecord), {'fetchedAt': _fetchedAt},
                      isCurrent: () => _active && generation == _generation);
              _nextSavedPage = 1;
            } catch (_) {
              _index = null;
              persistenceError =
                  'Call history loaded, but could not be saved for offline use.';
            }
            if (!_active || emit.isDone || generation != _generation) return;
            _rawTail = _index == null
                ? ordered.skip(HistorySnapshotPages.pageSize)
                : const <Map<dynamic, dynamic>>[];
            emit(CallsLoaded(
                calls: calls,
                hasMore: _hasSavedPage,
                refreshError: persistenceError));
          } catch (e, st) {
            logger?.error('Could not load call history',
                source: 'CallsBloc', stackTrace: st);
            if (_active && !emit.isDone && generation == _generation) {
              final error = e is CallHistoryAuthorizationException
                  ? CallsError(e.message,
                      title: 'Call history access not authorized',
                      retryLabel: 'Check access again')
                  : CallsError(e is ApiException
                      ? e.message
                      : 'Could not load call history. Please try again.');
              emit(previous == null
                  ? error
                  : previous.copyWith(
                      isRefreshing: false,
                      isLoadingMore: false,
                      isStale: true,
                      refreshError: error.error,
                      refreshRetryLabel: error.retryLabel));
            }
          } finally {
            _loading = false;
            _loadFinished?.complete(_requestStarted);
            _loadFinished = null;
          }
        }));

    // The endpoint returns recent calls in one request; continuation is local.
    on<LoadMoreCalls>((event, emit) async {
      final current = state;
      if (!_active ||
          (event.onlyWhileVisible && !_visible) ||
          _loading ||
          current is! CallsLoaded ||
          current.isLoadingMore ||
          !_hasSavedPage) {
        return;
      }
      final generation = _generation;
      emit(current.copyWith(
          isLoadingMore: true,
          refreshError: current.refreshError,
          refreshRetryLabel: current.refreshRetryLabel));
      try {
        final rawTail = _rawTail;
        final page = rawTail.isNotEmpty
            ? rawTail.take(HistorySnapshotPages.pageSize).toList()
            : await _pages.readPage(_index!, _nextSavedPage);
        if (!_active || emit.isDone || generation != _generation) return;
        if (event.onlyWhileVisible && !_visible) {
          emit(current);
          return;
        }
        if (page == null) {
          throw const FormatException('Missing saved call page.');
        }
        final calls = _parseCalls(page, skipMalformed: true);
        if (rawTail.isNotEmpty) {
          _rawTail = rawTail.skip(HistorySnapshotPages.pageSize);
        } else {
          _nextSavedPage++;
        }
        emit(current.copyWith(
            calls: [...current.calls, ...calls],
            hasMore: _hasSavedPage,
            refreshError: current.refreshError,
            refreshRetryLabel: current.refreshRetryLabel));
      } catch (_) {
        if (_active && !emit.isDone && generation == _generation) {
          emit(current.copyWith(
              paginationError: 'Could not read more saved calls.',
              refreshError: current.refreshError,
              refreshRetryLabel: current.refreshRetryLabel));
        }
      }
    });
  }

  List<Map<dynamic, dynamic>> _orderCallRecords(List<dynamic> items) {
    final order = [
      for (var position = 0; position < items.length; position++)
        (
          row: items[position] as Map<dynamic, dynamic>,
          time: _callSortTime(items[position] as Map<dynamic, dynamic>),
          position: position,
        )
    ];
    order.sort((a, b) {
      final byTime = b.time.compareTo(a.time);
      return byTime == 0 ? a.position.compareTo(b.position) : byTime;
    });
    return order.map((entry) => entry.row).toList(growable: false);
  }

  static final _historyDateFormat = DateFormat("yyyy-MM-dd'T'HH:mm:ss.SSS'Z'");
  static final _unknownTime = DateTime(1970);

  DateTime _callSortTime(Map<dynamic, dynamic> row) =>
      _callDate(row['created']) ?? _callDate(row['time']) ?? _unknownTime;

  DateTime? _callDate(dynamic value) {
    if (value is! String) return null;
    final iso = DateTime.tryParse(value);
    if (iso != null) return iso;
    try {
      return _historyDateFormat.parse(value);
    } on FormatException {
      return null;
    }
  }

  // Persist the fields accepted by the SDK Call model. Other response fields
  // are not part of the offline record. The model itself is built on demand.
  Map<String, dynamic> _storedCallRecord(Map<dynamic, dynamic> row) => {
        for (final name in const {
          'id',
          'name',
          'number',
          'privacyEnabled',
          'time',
          'callId',
          'sessionId',
          'spaceId',
          'roomId',
          'personId',
          'personEmail',
          'status',
          'direction',
          'type',
          'duration',
          'siteUrl',
          'webLink',
          'created',
          'started',
          'ended',
        })
          if (row.containsKey(name)) name: row[name],
      };

  List<Call> _parseCalls(List<dynamic> items, {bool skipMalformed = false}) {
    final calls = <Call>[];
    for (final item in items) {
      try {
        calls.add(Call.fromJson(Map<String, dynamic>.from(item as Map)));
      } on FormatException {
        if (!skipMalformed) rethrow;
      } on TypeError {
        if (!skipMalformed) rethrow;
      }
    }
    return calls;
  }

  @override
  Future<void> close() {
    _closing = true;
    ++_generation;
    _timer?.cancel();
    final pending = _pullRefresh;
    if (pending != null && !pending.isCompleted) pending.complete();
    _pullRefresh = null;
    return super.close();
  }

  Future<void> _completeRefresh(
      LoadCalls event, Future<void> Function() load) async {
    try {
      await load();
    } finally {
      final completion = event.completion;
      if (completion != null) {
        if (!completion.isCompleted) completion.complete();
        if (identical(_pullRefresh, completion)) _pullRefresh = null;
      }
    }
  }
}
