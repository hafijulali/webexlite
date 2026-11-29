import 'dart:async';

import 'package:flutter_bloc/flutter_bloc.dart';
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
  Timer? _timer;
  int _generation = 0;

  CallsBloc({required this.webexApis}) : super(CallsInitial()) {
    final cacheExpiryTime = settingsDatabase
            ?.get(Constants().cacheExpiryTimeSettingsKey, defaultValue: 60) ??
        60;
    _timer = Timer.periodic(Duration(minutes: cacheExpiryTime), (_) {
      add(const LoadCalls(forceRefresh: true));
    });

    on<LoadCalls>((event, emit) async {
      final generation = ++_generation;
      if (!event.forceRefresh) {
        try {
          final items = callsDatabase?.get('calls');
          final cachedAt = callsDatabase?.get('calls_cached_at') as int?;
          if (items is List &&
              callsDatabase?.get('calls_history_schema') == 1 &&
              cachedAt != null &&
              DateTime.now().millisecondsSinceEpoch - cachedAt <
                  Duration(minutes: cacheExpiryTime).inMilliseconds) {
            emit(CallsLoaded(calls: _parseCalls(items), hasMore: false));
            return;
          }
        } catch (e, st) {
          logger?.error('Failed to read call history cache',
              source: 'CallsBloc', stackTrace: st);
        }
      }

      emit(CallsLoading());
      try {
        final response = await webexApis.getCalls();
        if (emit.isDone || generation != _generation) return;
        final items = response['items'];
        if (items is! List) {
          throw const FormatException('Missing call history records');
        }
        final calls = _parseCalls(items)
          ..sort((a, b) => (b.created ?? DateTime(1970))
              .compareTo(a.created ?? DateTime(1970)));
        await callsDatabase?.putAll({
          'calls': calls.map((call) => call.toJson()).toList(),
          'calls_cached_at': DateTime.now().millisecondsSinceEpoch,
          'calls_history_schema': 1,
        });
        if (emit.isDone || generation != _generation) return;
        emit(CallsLoaded(calls: calls, hasMore: false));
      } catch (e, st) {
        logger?.error('Could not load call history',
            source: 'CallsBloc', stackTrace: st);
        if (!emit.isDone && generation == _generation) {
          emit(e is CallHistoryAuthorizationException
              ? CallsError(e.message,
                  title: 'Call history access not authorized',
                  retryLabel: 'Check access again')
              : CallsError(e is ApiException
                  ? e.message
                  : 'Could not load call history. Please try again.'));
        }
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
    _timer?.cancel();
    return super.close();
  }
}
