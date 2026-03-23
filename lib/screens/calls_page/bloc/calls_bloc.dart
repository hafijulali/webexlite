import 'dart:async';

import 'package:flutter_bloc/flutter_bloc.dart';
import 'package:webexapis/routes/calls/model.dart';
import 'package:webexapis/webexapis.dart';
import 'package:webexlite/init.dart';
import '../../../core/constants/constants.dart';

import 'calls_event.dart';
import 'calls_state.dart';

class CallsBloc extends Bloc<CallsEvent, CallsState> {
  final WebexApis webexApis;
  Timer? _timer;

  CallsBloc({required this.webexApis}) : super(CallsInitial()) {
    final cacheExpiryTime = settingsDatabase
            ?.get(Constants().cacheExpiryTimeSettingsKey, defaultValue: 60) ??
        60;
    _timer = Timer.periodic(Duration(minutes: cacheExpiryTime), (timer) {
      logger?.debug('Cache expired, forcing refresh', source: 'CallsBloc');
      add(const LoadCalls(forceRefresh: true));
    });

    on<LoadCalls>((event, emit) async {
      if (!event.forceRefresh) {
        try {
          final cachedItems = callsDatabase?.get('calls');
          if (cachedItems != null) {
            final calls = (cachedItems as List)
                .map((item) {
                  try {
                    return Call.fromJson(Map<String, dynamic>.from(item));
                  } catch (e, st) {
                    logger?.error(
                      'Error parsing cached call',
                      source: 'CallsBloc',
                      stackTrace: st,
                      extra: {'json_data': item},
                      tags: {'parsing_context': 'cached_call'},
                    );
                    return null;
                  }
                })
                .whereType<Call>()
                .toList();
            emit(CallsLoaded(calls: calls, hasMore: false));
            return;
          }
        } catch (e, st) {
          logger?.error('Failed to load calls from cache',
              source: 'CallsBloc', stackTrace: st);
        }
      }

      emit(CallsLoading());

      try {
        final response = await webexApis.getCalls(max: maxItems);
        if (response['items'] != null) {
          final calls = (response['items'] as List)
              .map((item) {
                try {
                  return Call.fromJson(item as Map<String, dynamic>);
                } catch (e, st) {
                  logger?.error(
                    'Error parsing API call',
                    source: 'CallsBloc',
                    stackTrace: st,
                    extra: {'json_data': item},
                    tags: {'parsing_context': 'api_call'},
                  );
                  return null;
                }
              })
              .whereType<Call>()
              .toList();
          await callsDatabase?.put('calls', response['items']);
          emit(CallsLoaded(
            calls: calls,
            hasMore: calls.length >= maxItems,
          ));
        } else {
          emit(CallsError(
              response['message'] as String? ?? 'Failed to load calls.'));
        }
      } catch (e, st) {
        logger?.error('Error during API call',
            source: 'CallsBloc', stackTrace: st);
        emit(CallsError(e.toString()));
      }
    });

    on<LoadMoreCalls>((event, emit) async {
      if (state is! CallsLoaded) return;
      final currentState = state as CallsLoaded;

      if (!currentState.hasMore || currentState.isLoadingMore) return;

      emit(currentState.copyWith(isLoadingMore: true));

      try {
        final lastCall =
            currentState.calls.isNotEmpty ? currentState.calls.last : null;

        final response = await webexApis.getCalls(
          max: maxItems,
          before: lastCall?.created?.toIso8601String(),
        );

        if (response['items'] != null) {
          final newCalls = (response['items'] as List)
              .map((item) {
                try {
                  return Call.fromJson(item as Map<String, dynamic>);
                } catch (e, st) {
                  logger?.error(
                    'Error parsing API call (load more)',
                    source: 'CallsBloc',
                    stackTrace: st,
                    extra: {'json_data': item},
                    tags: {'parsing_context': 'api_call'},
                  );
                  return null;
                }
              })
              .whereType<Call>()
              .toList();

          // Skip duplicates
          final filteredNewCalls = <Call>[];
          for (final call in newCalls) {
            if (currentState.calls.any((c) => c.id == call.id)) {
              continue;
            }
            filteredNewCalls.add(call);
          }

          final allCalls = [...currentState.calls, ...filteredNewCalls];
          emit(CallsLoaded(
            calls: allCalls,
            hasMore: filteredNewCalls.length >= maxItems,
            isLoadingMore: false,
          ));
        }
      } catch (e, st) {
        logger?.error('Error loading more calls',
            source: 'CallsBloc',
            stackTrace: st,
            extra: {'error': e.toString()});
        emit(currentState.copyWith(isLoadingMore: false));
      }
    });
  }

  @override
  Future<void> close() {
    _timer?.cancel();
    return super.close();
  }
}
