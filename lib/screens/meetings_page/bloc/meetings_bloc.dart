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
  int _generation = 0;
  final _visitedPageLinks = <String>{};

  MeetingsBloc({required this.webexApis}) : super(MeetingsInitial()) {
    final cacheExpiryTime = settingsDatabase
            ?.get(Constants().cacheExpiryTimeSettingsKey, defaultValue: 60) ??
        60;
    _timer = Timer.periodic(Duration(minutes: cacheExpiryTime), (timer) {
      logger?.debug('Cache expired, forcing refresh', source: 'MeetingsBloc');
      add(const LoadMeetings(forceRefresh: true));
    });

    on<LoadMeetings>((event, emit) async {
      final generation = ++_generation;
      _visitedPageLinks.clear();
      if (!event.forceRefresh) {
        try {
          final cachedItems = meetingsDatabase?.get('meetings');
          final cachedAt = meetingsDatabase?.get('meetings_cached_at') as int?;
          if (cachedItems is List &&
              cachedAt != null &&
              DateTime.now().millisecondsSinceEpoch - cachedAt <
                  Duration(minutes: cacheExpiryTime).inMilliseconds &&
              meetingsDatabase!.containsKey('meetings_next_link')) {
            final meetings = cachedItems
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
              hasMore: meetingsDatabase!.get('meetings_next_link') != null,
              nextLink: meetingsDatabase!.get('meetings_next_link') as String?,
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
        if (emit.isDone || generation != _generation) return;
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
          final nextLink = response['nextLink'] as String?;
          await _cacheMeetings(meetings, nextLink);
          if (emit.isDone || generation != _generation) return;
          emit(MeetingsLoaded(
            meetings: meetings,
            hasMore: nextLink != null,
            nextLink: nextLink,
          ));
        } else {
          emit(MeetingsError(
              response['message'] as String? ?? 'Failed to load meetings.'));
        }
      } catch (e, st) {
        logger?.error('Error during API call',
            source: 'MeetingsBloc', stackTrace: st);
        if (!emit.isDone && generation == _generation) {
          emit(MeetingsError('Could not load meetings. Please try again.'));
        }
      }
    });

    on<LoadMoreMeetings>((event, emit) async {
      if (state is! MeetingsLoaded) return;
      final currentState = state as MeetingsLoaded;

      if (!currentState.hasMore || currentState.isLoadingMore) return;
      if (currentState.nextLink == null) return;

      final generation = _generation;
      final loadingState = currentState.copyWith(isLoadingMore: true);
      emit(loadingState);

      try {
        final response =
            await webexApis.getMeetingsFromLink(currentState.nextLink!);
        if (emit.isDone ||
            generation != _generation ||
            !identical(state, loadingState)) {
          return;
        }

        if (response['items'] is List) {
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
          final seen =
              currentState.meetings.map((meeting) => meeting.id).toSet();
          final filteredNewMeetings = <Meeting>[];
          for (final meeting in newMeetings) {
            if (seen.add(meeting.id)) filteredNewMeetings.add(meeting);
          }

          final allMeetings = [
            ...currentState.meetings,
            ...filteredNewMeetings
          ];
          _visitedPageLinks.add(currentState.nextLink!);
          final returnedLink = response['nextLink'] as String?;
          final nextLink =
              _visitedPageLinks.contains(returnedLink) ? null : returnedLink;
          await _cacheMeetings(allMeetings, nextLink);
          if (emit.isDone ||
              generation != _generation ||
              !identical(state, loadingState)) {
            return;
          }
          emit(MeetingsLoaded(
            meetings: allMeetings,
            hasMore: nextLink != null,
            isLoadingMore: false,
            nextLink: nextLink,
          ));
        } else {
          throw StateError('Missing meeting page items');
        }
      } catch (e, st) {
        logger?.error('Error loading more meetings',
            source: 'MeetingsBloc',
            stackTrace: st,
            extra: {'error': e.toString()});
        if (!emit.isDone &&
            generation == _generation &&
            identical(state, loadingState)) {
          emit(currentState.copyWith(
              isLoadingMore: false,
              paginationError: 'Could not load more meetings.'));
        }
      }
    });
  }

  Future<void> _cacheMeetings(List<Meeting> meetings, String? nextLink) async {
    await meetingsDatabase?.putAll({
      'meetings': meetings.map((meeting) => meeting.toJson()).toList(),
      'meetings_next_link': nextLink,
      'meetings_cached_at': DateTime.now().millisecondsSinceEpoch,
    });
  }

  @override
  Future<void> close() {
    _timer?.cancel();
    return super.close();
  }
}
