import 'dart:async';

import 'package:flutter_bloc/flutter_bloc.dart';
import 'package:webexapis/routes/meetings/model.dart';
import 'package:webexapis/webexapis.dart';
import 'package:webexlite/init.dart';
import '../../../core/constants/constants.dart';

import 'meetings_event.dart';
import 'meetings_state.dart';

class MeetingsBloc extends Bloc<MeetingsEvent, MeetingsState> {
  final WebexApis webexApis;
  Timer? _timer;

  MeetingsBloc({required this.webexApis}) : super(MeetingsInitial()) {
    final cacheExpiryTime = settingsDatabase
            ?.get(Constants().cacheExpiryTimeSettingsKey, defaultValue: 60) ??
        60;
    _timer = Timer.periodic(Duration(minutes: cacheExpiryTime), (timer) {
      logger?.debug('Cache expired, forcing refresh', source: 'MeetingsBloc');
      add(const LoadMeetings(forceRefresh: true));
    });

    on<LoadMeetings>((event, emit) async {
      if (!event.forceRefresh) {
        try {
          final cachedItems = meetingsDatabase?.get('meetings');
          if (cachedItems != null) {
            final meetings = (cachedItems as List)
                .map((item) {
                  try {
                    return Meeting.fromJson(Map<String, dynamic>.from(item));
                  } catch (e, st) {
                    logger?.error(
                      'Error parsing cached meeting',
                      source: 'MeetingsBloc',
                      stackTrace: st,
                      extra: {'json_data': item},
                      tags: {'parsing_context': 'cached_meeting'},
                    );
                    return null;
                  }
                })
                .whereType<Meeting>()
                .toList();
            emit(MeetingsLoaded(
              meetings: meetings,
              hasMore: false,
            ));
            return;
          }
        } catch (e, st) {
          logger?.error('Failed to load meetings from cache',
              source: 'MeetingsBloc', stackTrace: st);
        }
      }

      emit(MeetingsLoading());

      try {
        final response = await webexApis.getMeetings(max: maxItems);
        if (response['items'] != null) {
          final meetings = (response['items'] as List)
              .map((item) {
                try {
                  return Meeting.fromJson(item as Map<String, dynamic>);
                } catch (e, st) {
                  logger?.error(
                    'Error parsing API meeting',
                    source: 'MeetingsBloc',
                    stackTrace: st,
                    extra: {'json_data': item},
                    tags: {'parsing_context': 'api_meeting'},
                  );
                  return null;
                }
              })
              .whereType<Meeting>()
              .toList();
          await meetingsDatabase?.put('meetings', response['items']);
          emit(MeetingsLoaded(
            meetings: meetings,
            hasMore: meetings.length >= maxItems,
          ));
        } else {
          emit(MeetingsError(
              response['message'] as String? ?? 'Failed to load meetings.'));
        }
      } catch (e, st) {
        logger?.error('Error during API call',
            source: 'MeetingsBloc', stackTrace: st);
        emit(MeetingsError(e.toString()));
      }
    });

    on<LoadMoreMeetings>((event, emit) async {
      if (state is! MeetingsLoaded) return;
      final currentState = state as MeetingsLoaded;

      if (!currentState.hasMore || currentState.isLoadingMore) return;

      emit(currentState.copyWith(isLoadingMore: true));

      try {
        final lastMeeting = currentState.meetings.isNotEmpty
            ? currentState.meetings.last
            : null;

        final response = await webexApis.getMeetings(max: maxItems);

        if (response['items'] != null) {
          final newMeetings = (response['items'] as List)
              .map((item) {
                try {
                  return Meeting.fromJson(item as Map<String, dynamic>);
                } catch (e, st) {
                  logger?.error(
                    'Error parsing API meeting (load more)',
                    source: 'MeetingsBloc',
                    stackTrace: st,
                    extra: {'json_data': item},
                    tags: {'parsing_context': 'api_meeting'},
                  );
                  return null;
                }
              })
              .whereType<Meeting>()
              .toList();

          // Skip duplicates
          final filteredNewMeetings = <Meeting>[];
          for (final meeting in newMeetings) {
            if (currentState.meetings.any((m) => m.id == meeting.id)) {
              continue;
            }
            filteredNewMeetings.add(meeting);
          }

          final allMeetings = [
            ...currentState.meetings,
            ...filteredNewMeetings
          ];
          emit(MeetingsLoaded(
            meetings: allMeetings,
            hasMore: filteredNewMeetings.length >= maxItems,
            isLoadingMore: false,
          ));
        }
      } catch (e, st) {
        logger?.error('Error loading more meetings',
            source: 'MeetingsBloc',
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
