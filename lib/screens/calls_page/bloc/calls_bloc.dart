import 'dart:async';

import 'package:flutter_bloc/flutter_bloc.dart';
import 'package:hive_ce/hive.dart';
import 'package:webexapis/core/apiexception.dart';
import 'package:webexapis/routes/calls/api.dart';
import 'package:webexapis/routes/calls/model.dart';
import 'package:webexapis/webexapis.dart';
import 'package:webexlite/init.dart';
import '../../../core/constants/constants.dart';

import 'calls_event.dart';
import 'calls_state.dart';

class CallsBloc extends Bloc<CallsEvent, CallsState> {
  final WebexApis webexApis;
  final _calls = callsHistory;
  final _eagerCalls = callsDatabase;
  final Box<dynamic>? _settings = settingsDatabase;
  final int _accountGeneration = currentAccountGeneration;
  final WebexApis? _publishedApi = activeWebexApi.value;
  bool _closing = false;
  bool get _active =>
      !_closing &&
      !isClosed &&
      !databaseRestoreInProgress.value &&
      !databaseRestoreNeedsRecovery &&
      _accountGeneration == currentAccountGeneration &&
      identical(_eagerCalls, callsDatabase) &&
      identical(_publishedApi, activeWebexApi.value) &&
      (_publishedApi == null || identical(_publishedApi, webexApis));
  Timer? _timer;
  int _generation = 0;
  bool _loading = false;
  int? _fetchedAt;
  Completer<void>? _loadFinished;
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

  CallsBloc({required this.webexApis}) : super(CallsInitial()) {
    final cacheExpiryTime = _settings
            ?.get(Constants().cacheExpiryTimeSettingsKey, defaultValue: 60) ??
        60;
    _timer = Timer.periodic(Duration(minutes: cacheExpiryTime), (_) {
      if (!_active) return;
      add(const LoadCalls(forceRefresh: true));
    });

    on<LoadCalls>((event, emit) => _completeRefresh(event, () async {
          if (!_active) return;
          if (_loading) {
            // A pull during the initial/background refresh joins that real request.
            if (event.completion != null) await _loadFinished?.future;
            return;
          }
          final generation = ++_generation;
          CallsLoaded? previous =
              state is CallsLoaded ? state as CallsLoaded : null;
          _loading = true;
          _loadFinished = Completer<void>();
          try {
            if (previous == null) {
              try {
                final items = await _calls?.read('calls');
                final cachedAt = await _calls?.read('calls_cached_at') as int?;
                final schema = await _calls?.read('calls_history_schema');
                if (!_active || emit.isDone || generation != _generation) {
                  return;
                }
                if (items is List && schema == 1 && cachedAt != null) {
                  previous =
                      CallsLoaded(calls: _parseCalls(items), hasMore: false);
                  _fetchedAt = cachedAt;
                }
              } catch (e, st) {
                logger?.error('Failed to read call history cache',
                    source: 'CallsBloc', stackTrace: st);
              }
            }
            if (!_active || emit.isDone || generation != _generation) return;
            final stale = _fetchedAt == null ||
                DateTime.now().millisecondsSinceEpoch < _fetchedAt! ||
                DateTime.now().millisecondsSinceEpoch - _fetchedAt! >=
                    Duration(minutes: cacheExpiryTime).inMilliseconds;
            if (previous != null && !stale && !event.forceRefresh) {
              emit(previous.copyWith(isRefreshing: false));
              return;
            }
            emit(previous?.copyWith(isRefreshing: true, isStale: stale) ??
                CallsLoading());
            final response = await webexApis.getCalls();
            if (!_active || emit.isDone || generation != _generation) return;
            final items = response['items'];
            if (items is! List) {
              throw const FormatException('Missing call history records');
            }
            final calls = _parseCalls(items)
              ..sort((a, b) => (b.created ?? DateTime(1970))
                  .compareTo(a.created ?? DateTime(1970)));
            _fetchedAt = DateTime.now().millisecondsSinceEpoch;
            String? persistenceError;
            try {
              await _calls?.putAll({
                'calls': calls.map((call) => call.toJson()).toList(),
                'calls_cached_at': _fetchedAt,
                'calls_history_schema': 1,
              });
            } catch (_) {
              persistenceError =
                  'Call history loaded, but could not be saved for offline use.';
            }
            if (!_active || emit.isDone || generation != _generation) return;
            emit(CallsLoaded(
                calls: calls, hasMore: false, refreshError: persistenceError));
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
                      isStale: true,
                      refreshError: error.error,
                      refreshRetryLabel: error.retryLabel));
            }
          } finally {
            _loading = false;
            _loadFinished?.complete();
            _loadFinished = null;
          }
        }));

    // Kept for existing callers; recent call history is not paginated.
    on<LoadMoreCalls>((event, emit) {});
  }

  List<Call> _parseCalls(List<dynamic> items) {
    return items
        .map((item) => Call.fromJson(Map<String, dynamic>.from(item as Map)))
        .toList();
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
