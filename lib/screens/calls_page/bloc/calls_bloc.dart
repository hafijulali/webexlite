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
  final Box<dynamic>? _calls = callsDatabase;
  final Box<dynamic>? _settings = settingsDatabase;
  final int _accountGeneration = currentAccountGeneration;
  final WebexApis? _publishedApi = activeWebexApi.value;
  bool get _active =>
      !isClosed &&
      !databaseRestoreInProgress.value &&
      !databaseRestoreNeedsRecovery &&
      _accountGeneration == currentAccountGeneration &&
      identical(_calls, callsDatabase) &&
      identical(_publishedApi, activeWebexApi.value) &&
      (_publishedApi == null || identical(_publishedApi, webexApis));
  Timer? _timer;
  int _generation = 0;
  bool _loading = false;
  int? _fetchedAt;

  CallsBloc({required this.webexApis}) : super(CallsInitial()) {
    final cacheExpiryTime = _settings
            ?.get(Constants().cacheExpiryTimeSettingsKey, defaultValue: 60) ??
        60;
    _timer = Timer.periodic(Duration(minutes: cacheExpiryTime), (_) {
      if (!_active) return;
      add(const LoadCalls(forceRefresh: true));
    });

    on<LoadCalls>((event, emit) async {
      if (!_active || _loading) return;
      final generation = ++_generation;
      CallsLoaded? previous =
          state is CallsLoaded ? state as CallsLoaded : null;
      if (previous == null) {
        try {
          final items = _calls?.get('calls');
          final cachedAt = _calls?.get('calls_cached_at') as int?;
          if (items is List &&
              _calls?.get('calls_history_schema') == 1 &&
              cachedAt != null) {
            previous = CallsLoaded(calls: _parseCalls(items), hasMore: false);
            _fetchedAt = cachedAt;
          }
        } catch (e, st) {
          logger?.error('Failed to read call history cache',
              source: 'CallsBloc', stackTrace: st);
        }
      }
      final stale = _fetchedAt == null ||
          DateTime.now().millisecondsSinceEpoch < _fetchedAt! ||
          DateTime.now().millisecondsSinceEpoch - _fetchedAt! >=
              Duration(minutes: cacheExpiryTime).inMilliseconds;
      if (previous != null && !stale && !event.forceRefresh) {
        emit(previous.copyWith(isRefreshing: false));
        return;
      }
      _loading = true;
      emit(previous?.copyWith(isRefreshing: true, isStale: stale) ??
          CallsLoading());
      try {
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
      }
    });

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
    ++_generation;
    _timer?.cancel();
    return super.close();
  }
}
