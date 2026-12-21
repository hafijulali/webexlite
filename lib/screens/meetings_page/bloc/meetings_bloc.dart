import 'dart:async';

import 'package:dio/dio.dart';
import 'package:flutter_bloc/flutter_bloc.dart';
import 'package:hive_ce/hive.dart';
import 'package:webexapis/core/apiexception.dart';
import 'package:webexapis/routes/meetings/model.dart';
import 'package:webexapis/webexapis.dart';
import 'package:webexlite/init.dart';
import '../../../core/constants/constants.dart';

import 'meetings_event.dart';
import 'meetings_state.dart';

// Never include exception messages, request metadata, or response payloads in
// diagnostics: they may contain credentials or private calendar information.
Map<String, dynamic> _failureDetails(Object error) {
  int? status;
  if (error is DioException) {
    status = error.response?.statusCode;
  } else if (error is ApiException) {
    final match = RegExp(r'\bHTTP ([1-5]\d{2})\b').firstMatch(error.message);
    status = int.tryParse(match?.group(1) ?? '');
  }
  return {
    'exception_type': error.runtimeType.toString(),
    if (error is DioException) 'dio_type': error.type.name,
    if (status != null && status >= 100 && status <= 599) 'http_status': status,
  };
}

class MeetingsBloc extends Bloc<MeetingsEvent, MeetingsState> {
  final WebexApis webexApis;
  final _meetings = meetingsHistory;
  final _eagerMeetings = meetingsDatabase;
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
      identical(_eagerMeetings, meetingsDatabase) &&
      identical(_publishedApi, activeWebexApi.value) &&
      (_publishedApi == null || identical(_publishedApi, webexApis));
  Timer? _timer;
  int _generation = 0;
  int? _snapshotFetchedAt;
  String? _snapshotQueryDay;
  Future<void> _cacheWrites = Future.value();
  final _visitedPageLinks = <String>{};
  bool _loading = false;
  bool _cacheNeedsRepair = false;
  Completer<void>? _loadFinished;
  Completer<void>? _pullRefresh;

  /// Completes after the actual refresh (including persistence), not cache emit.
  Future<void> refresh() {
    if (!_active) return Future<void>.value();
    if (_pullRefresh != null) return _pullRefresh!.future;
    final completion = Completer<void>();
    _pullRefresh = completion;
    add(LoadMeetings(forceRefresh: true, completion: completion));
    return completion.future;
  }

  MeetingsBloc({required this.webexApis}) : super(MeetingsInitial()) {
    final cacheExpiryTime = _settings
            ?.get(Constants().cacheExpiryTimeSettingsKey, defaultValue: 60) ??
        60;
    _timer = Timer.periodic(Duration(minutes: cacheExpiryTime), (timer) {
      if (!_active) return;
      logger?.debug('Cache expired, forcing refresh', source: 'MeetingsBloc');
      add(const LoadMeetings(forceRefresh: true));
    });

    on<LoadMeetings>((event, emit) => _completeRefresh(event, () async {
          if (!_active) return;
          if (_loading) {
            // A pull during the initial/background refresh joins that real request.
            if (event.completion != null) await _loadFinished?.future;
            return;
          }
          var generation = _generation;
          final now = DateTime.now();
          final queryStart = DateTime(now.year, now.month, now.day);
          final queryDay = queryStart.toIso8601String();
          MeetingsLoaded? previous =
              state is MeetingsLoaded ? state as MeetingsLoaded : null;
          _loading = true;
          _loadFinished = Completer<void>();
          try {
            if (previous == null) {
              try {
                final cachedItems = await _meetings?.read('meetings');
                final cachedAt =
                    await _meetings?.read('meetings_cached_at') as int?;
                final schema = await _meetings?.read('meetings_query_version');
                final day = await _meetings?.read('meetings_query_day');
                final next = await _meetings?.read('meetings_next_link');
                final hasNextLink =
                    await _meetings?.containsKey('meetings_next_link');
                if (!_active || emit.isDone || generation != _generation) {
                  return;
                }
                if (cachedItems is List &&
                    cachedAt != null &&
                    schema == 1 &&
                    day is String &&
                    hasNextLink == true) {
                  final meetings = cachedItems
                      .map((item) {
                        try {
                          return Meeting.fromJson(
                              Map<String, dynamic>.from(item));
                        } catch (e, st) {
                          _cacheNeedsRepair = true;
                          logger?.error(
                            'Error parsing cached meeting',
                            source: 'MeetingsBloc',
                            stackTrace: st,
                            extra: _failureDetails(e),
                            tags: {'parsing_context': 'cached_meeting'},
                          );
                          return null;
                        }
                      })
                      .whereType<Meeting>()
                      .toList();
                  _snapshotFetchedAt = cachedAt;
                  _snapshotQueryDay = day;
                  previous = MeetingsLoaded(
                    meetings: meetings,
                    hasMore: next != null,
                    nextLink: next as String?,
                  );
                }
              } catch (e, st) {
                logger?.error('Failed to load meetings from cache',
                    source: 'MeetingsBloc', stackTrace: st);
              }
            }
            if (!_active || emit.isDone || generation != _generation) return;
            final currentQuery = _snapshotQueryDay == queryDay;
            final stale = !currentQuery ||
                _cacheNeedsRepair ||
                _snapshotFetchedAt == null ||
                now.millisecondsSinceEpoch < _snapshotFetchedAt! ||
                now.millisecondsSinceEpoch - _snapshotFetchedAt! >=
                    Duration(minutes: cacheExpiryTime).inMilliseconds;
            if (previous != null && !currentQuery) {
              previous = previous.copyWith(
                  hasMore: false, clearNextLink: true, isCurrentQuery: false);
            }
            if (previous != null && !stale && !event.forceRefresh) {
              if (!identical(previous, state)) emit(previous);
              return;
            }
            // A fresh local read does not supersede active pagination.
            generation = ++_generation;
            emit(previous?.copyWith(
                    isRefreshing: true, isLoadingMore: false, isStale: stale) ??
                MeetingsLoading());
            // The API defaults to one meetingSeries entry per recurring series and
            // a range starting now. Calendar views need occurrences, including
            // earlier today, rather than only each series' next future occurrence.
            // Use the existing same-endpoint guarded query/link API so this does
            // not require changing the shared WebexApis dependency contract.
            final query = Uri(queryParameters: {
              'meetingType': 'scheduledMeeting',
              'from': queryStart.toUtc().toIso8601String(),
              'to': DateTime(now.year, now.month, now.day + 30)
                  .toUtc()
                  .toIso8601String(),
              'max': maxItems.clamp(1, 100).toString(),
            });
            final response =
                await webexApis.getMeetingsFromLink(query.toString());
            if (!_active || emit.isDone || generation != _generation) return;
            if (response['items'] != null) {
              final meetings = (response['items'] as List)
                  .map((item) => Meeting.fromJson(item as Map<String, dynamic>))
                  .toList();
              final nextLink = response['nextLink'] as String?;
              final fetchedAt = DateTime.now().millisecondsSinceEpoch;
              _snapshotFetchedAt = fetchedAt;
              _snapshotQueryDay = queryDay;
              _cacheNeedsRepair = false;
              _visitedPageLinks.clear();
              String? persistenceError;
              try {
                await _cacheMeetings(meetings, nextLink,
                    generation: generation,
                    fetchedAt: fetchedAt,
                    queryDay: queryDay);
              } catch (_) {
                persistenceError =
                    'Meetings loaded, but could not be saved for offline use.';
              }
              if (!_active || emit.isDone || generation != _generation) return;
              emit(MeetingsLoaded(
                meetings: meetings,
                hasMore: nextLink != null,
                nextLink: nextLink,
                refreshError: persistenceError,
                snapshotRevision: generation,
              ));
            } else {
              throw StateError('Missing meeting response items');
            }
          } catch (e, st) {
            final details = _failureDetails(e);
            logger?.error('Error during API call',
                source: 'MeetingsBloc', stackTrace: st, extra: details);
            if (_active && !emit.isDone && generation == _generation) {
              final status = details['http_status'];
              final message = status == null
                  ? 'Could not load meetings. Please try again.'
                  : 'Could not load meetings (HTTP $status). Please try again.';
              emit(previous == null
                  ? MeetingsError(message)
                  : previous.copyWith(
                      isRefreshing: false,
                      isLoadingMore: false,
                      isStale: true,
                      refreshError: message));
            }
          } finally {
            _loading = false;
            _loadFinished?.complete();
            _loadFinished = null;
          }
        }));

    on<LoadMoreMeetings>((event, emit) async {
      if (!_active) return;
      if (state is! MeetingsLoaded) return;
      final currentState = state as MeetingsLoaded;

      if (!currentState.hasMore ||
          currentState.isLoadingMore ||
          currentState.isRefreshing ||
          !currentState.isCurrentQuery ||
          _cacheNeedsRepair ||
          _loading) {
        return;
      }
      if (currentState.nextLink == null) return;
      final now = DateTime.now();
      if (_snapshotQueryDay !=
          DateTime(now.year, now.month, now.day).toIso8601String()) {
        add(const LoadMeetings());
        return;
      }

      final generation = _generation;
      final fetchedAt = _snapshotFetchedAt;
      final queryDay = _snapshotQueryDay;
      if (fetchedAt == null || queryDay == null) return;
      final loadingState = currentState.copyWith(isLoadingMore: true);
      emit(loadingState);

      try {
        final response =
            await webexApis.getMeetingsFromLink(currentState.nextLink!);
        if (!_active ||
            emit.isDone ||
            generation != _generation ||
            !identical(state, loadingState)) {
          return;
        }

        if (response['items'] is List) {
          final newMeetings = (response['items'] as List)
              .map((item) => Meeting.fromJson(item as Map<String, dynamic>))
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
          String? persistenceError;
          try {
            await _cacheMeetings(allMeetings, nextLink,
                generation: generation,
                fetchedAt: fetchedAt,
                queryDay: queryDay);
          } catch (_) {
            persistenceError =
                'Meetings loaded, but could not be saved for offline use.';
          }
          if (!_active ||
              emit.isDone ||
              generation != _generation ||
              !identical(state, loadingState)) {
            return;
          }
          emit(MeetingsLoaded(
            meetings: allMeetings,
            hasMore: nextLink != null,
            isLoadingMore: false,
            nextLink: nextLink,
            isStale: currentState.isStale,
            refreshError: persistenceError,
            snapshotRevision: currentState.snapshotRevision,
          ));
        } else {
          throw StateError('Missing meeting page items');
        }
      } catch (e, st) {
        final details = _failureDetails(e);
        logger?.error('Error loading more meetings',
            source: 'MeetingsBloc', stackTrace: st, extra: details);
        if (_active &&
            !emit.isDone &&
            generation == _generation &&
            identical(state, loadingState)) {
          final status = details['http_status'];
          emit(currentState.copyWith(
              isLoadingMore: false,
              paginationError: status == null
                  ? 'Could not load more meetings.'
                  : 'Could not load more meetings (HTTP $status).'));
        }
      }
    });
  }

  Future<void> _cacheMeetings(List<Meeting> meetings, String? nextLink,
      {required int generation,
      required int fetchedAt,
      required String queryDay}) {
    final write = _cacheWrites.then((_) async {
      if (!_active || generation != _generation) return;
      await _meetings?.putAll({
        'meetings': meetings.map((meeting) => meeting.toJson()).toList(),
        'meetings_next_link': nextLink,
        'meetings_cached_at': fetchedAt,
        'meetings_query_version': 1,
        'meetings_query_day': queryDay,
      });
    });
    // A failed write still reaches its event handler, without blocking later IO.
    _cacheWrites = write.onError((_, __) {});
    return write;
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
      LoadMeetings event, Future<void> Function() load) async {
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
