import '../../../core/services/history_snapshot_pages.dart';
import '../../../core/services/meeting_notifications.dart';
import 'dart:async';

import 'package:webexlite/core/services/automatic_database_recovery.dart';
import 'package:dio/dio.dart';
import 'package:flutter_bloc/flutter_bloc.dart';
import 'package:hive_ce/hive.dart';
import 'package:webexapis/core/apiexception.dart';
import 'package:webexapis/routes/meetings/model.dart';
import 'package:webexapis/webexapis.dart';
import 'package:webexlite/init.dart';
import '../../../core/services/cache_strategy.dart';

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
  final CacheStrategy cacheStrategy;
  final _meetings = meetingsHistory;
  late final _pages = HistorySnapshotPages(_meetings, 'meetings');
  HistorySnapshotIndex? _index;
  Iterable<dynamic> _legacyTail = const [];
  int _nextSavedPage = 0;
  bool get hasSavedPage =>
      _legacyTail.isNotEmpty || _nextSavedPage < (_index?.keys.length ?? 0);
  final _eagerMeetings = meetingsDatabase;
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
  bool _requestStarted = false;
  bool _cacheNeedsRepair = false;
  bool _hasSavedSnapshot = false;
  bool _replaceWhenComplete = false;
  Completer<bool>? _loadFinished;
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

  MeetingsBloc({
    required this.webexApis,
    this.cacheStrategy = CacheStrategy.mid,
  }) : super(MeetingsInitial()) {
    if (cacheStrategy.maxAge(settings: _settings) case final interval?) {
      _timer = Timer.periodic(interval, (_) {
        if (!_active || !_visible) return;
        add(const LoadMeetings(onlyWhileVisible: true));
      });
    }

    on<LoadMeetings>((event, emit) => _completeRefresh(event, () async {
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
          final now = DateTime.now();
          final queryStart = DateTime(now.year, now.month, now.day);
          final queryDay = queryStart.toIso8601String();
          MeetingsLoaded? previous =
              state is MeetingsLoaded ? state as MeetingsLoaded : null;
          _loading = true;
          _loadFinished = Completer<bool>();
          _requestStarted = false;
          try {
            if (previous == null) {
              try {
                _index = null;
                _nextSavedPage = 0;
                _legacyTail = const [];
                List<Meeting>? cachedMeetings;
                int? cachedAt;
                String? day;
                String? next;
                try {
                  final index = await _pages.readIndex();
                  if (!_active || !wantsLoad()) return;
                  final timestamp = index?.metadata['fetchedAt'];
                  final queryDay = index?.metadata['day'];
                  final cursor = index?.metadata['next'];
                  if (index != null &&
                      timestamp is int &&
                      queryDay is String &&
                      DateTime.tryParse(queryDay) != null &&
                      index.metadata.containsKey('next') &&
                      (cursor == null || cursor is String)) {
                    final head = index.keys.isEmpty
                        ? const []
                        : await _pages.readPage(index, 0);
                    if (!_active || emit.isDone || generation != _generation) {
                      return;
                    }
                    if (head != null &&
                        (index.keys.isEmpty || head.isNotEmpty)) {
                      final parsed = _parseCachedMeetings(head);
                      if (index.keys.isEmpty || parsed.isNotEmpty) {
                        cachedMeetings = parsed;
                        cachedAt = timestamp;
                        day = queryDay;
                        next = cursor as String?;
                        _index = index;
                        _nextSavedPage = 1;
                      }
                    }
                  }
                } catch (_) {
                  // The paged head is unusable. Try the retained snapshot.
                }
                if (!_active || emit.isDone || generation != _generation) {
                  return;
                }
                if (cachedMeetings == null) {
                  _cacheNeedsRepair = false;
                  cachedAt =
                      await _meetings?.read('meetings_cached_at') as int?;
                  day = await _meetings?.read('meetings_query_day') as String?;
                  final schema =
                      await _meetings?.read('meetings_query_version');
                  if (cachedAt != null &&
                      day != null &&
                      schema == 1 &&
                      await _meetings?.containsKey('meetings_next_link') ==
                          true) {
                    next =
                        await _meetings?.read('meetings_next_link') as String?;
                    if (!_active || !wantsLoad()) return;
                    final legacy = await _meetings?.read('meetings');
                    if (!_active || emit.isDone || generation != _generation) {
                      return;
                    }
                    if (legacy is List) {
                      cachedMeetings = _parseCachedMeetings(
                          legacy.take(HistorySnapshotPages.pageSize).toList());
                      _legacyTail = legacy.skip(HistorySnapshotPages.pageSize);
                    }
                  }
                }
                if (!_active || emit.isDone || generation != _generation) {
                  return;
                }
                if (cachedMeetings != null && cachedAt != null && day != null) {
                  _snapshotFetchedAt = cachedAt;
                  _snapshotQueryDay = day;
                  _hasSavedSnapshot = true;
                  previous = MeetingsLoaded(
                    meetings: cachedMeetings,
                    hasMore: hasSavedPage || next != null,
                    nextLink: next,
                  );
                }
              } catch (e, st) {
                logger?.error('Failed to load meetings from cache',
                    source: 'MeetingsBloc', stackTrace: st);
              }
            }
            if (!_active ||
                emit.isDone ||
                generation != _generation ||
                !wantsLoad()) {
              return;
            }
            final currentQuery = _snapshotQueryDay == queryDay;
            final stale = !currentQuery ||
                _cacheNeedsRepair ||
                !cacheStrategy.isFresh(_snapshotFetchedAt,
                    now: now, settings: _settings);
            if (previous != null && !currentQuery) {
              previous = previous.copyWith(
                  hasMore: hasSavedPage,
                  clearNextLink: true,
                  isCurrentQuery: false);
            }
            if (previous != null && !stale && !event.forceRefresh) {
              if (!identical(previous, state)) emit(previous);
              await event.beforeRequest?.call();
              return;
            }
            // A fresh local read does not supersede active pagination.
            generation = ++_generation;
            emit(previous?.copyWith(
                    isRefreshing: true, isLoadingMore: false, isStale: stale) ??
                (event.beforeRequest != null
                    ? const MeetingsLoaded(
                        meetings: [], hasMore: false, isRefreshing: true)
                    : MeetingsLoading()));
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
            if (event.beforeRequest case final frame?) await frame();
            if (!_active || emit.isDone || generation != _generation) return;
            bool stopForHiddenTab() {
              if (wantsLoad()) return false;
              emit(previous?.copyWith(
                      isRefreshing: false, isLoadingMore: false) ??
                  MeetingsInitial());
              return true;
            }

            if (stopForHiddenTab()) return;
            _requestStarted = true;
            final response =
                await webexApis.getMeetingsFromLink(query.toString());
            if (!_active || emit.isDone || generation != _generation) return;
            if (stopForHiddenTab()) return;
            if (response['items'] != null) {
              final rows = response['items'] as List;
              unawaited(meetingNotifications.fetched(webexApis, rows));
              final meetings = rows
                  .map((item) => Meeting.fromJson(item as Map<String, dynamic>))
                  .toList();
              final nextLink = response['nextLink'] as String?;
              final fetchedAt = DateTime.now().millisecondsSinceEpoch;
              _snapshotFetchedAt = fetchedAt;
              _snapshotQueryDay = queryDay;
              _cacheNeedsRepair = false;
              _visitedPageLinks.clear();
              _index = null;
              _nextSavedPage = 0;
              _legacyTail = const [];
              String? persistenceError;
              // Keep the durable snapshot reachable until this REST query
              // has covered its full range. The new prefix remains live in UI.
              _replaceWhenComplete = _hasSavedSnapshot && nextLink != null;
              try {
                if (!_replaceWhenComplete) {
                  await _cacheMeetings(meetings, nextLink,
                      generation: generation,
                      fetchedAt: fetchedAt,
                      queryDay: queryDay);
                }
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
            _loadFinished?.complete(_requestStarted);
            _loadFinished = null;
          }
        }));

    on<LoadMoreMeetings>((event, emit) async {
      if (!_active || (event.onlyWhileVisible && !_visible)) return;
      if (state is! MeetingsLoaded) return;
      final currentState = state as MeetingsLoaded;

      if (!currentState.hasMore ||
          currentState.isLoadingMore ||
          currentState.isRefreshing ||
          _loading) {
        return;
      }
      if (hasSavedPage) {
        await _loadSavedPage(currentState, emit,
            onlyWhileVisible: event.onlyWhileVisible);
        return;
      }
      if (!currentState.isCurrentQuery || _cacheNeedsRepair || _loading) {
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

        if (event.onlyWhileVisible && !_visible) {
          emit(currentState);
          return;
        }
        if (response['items'] is List) {
          final rows = response['items'] as List;
          unawaited(meetingNotifications.fetched(webexApis, rows));
          final newMeetings = rows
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
          final returnedLink = response['nextLink'] as String?;
          if (returnedLink == currentState.nextLink ||
              _visitedPageLinks.contains(returnedLink)) {
            throw const FormatException('Repeated meetings pagination link.');
          }
          _visitedPageLinks.add(currentState.nextLink!);
          final nextLink = returnedLink;
          String? persistenceError;
          try {
            if (!_replaceWhenComplete || returnedLink == null) {
              await _cacheMeetings(
                  _index == null ? allMeetings : filteredNewMeetings, nextLink,
                  append: _index != null,
                  generation: generation,
                  fetchedAt: fetchedAt,
                  queryDay: queryDay);
            }
          } catch (_) {
            // The new page remains usable in memory, but it is not part of
            // the durable prefix. Rebuild that prefix before saving a later
            // cursor so a reopen cannot skip the page whose write failed.
            if (_active &&
                generation == _generation &&
                identical(state, loadingState)) {
              _index = null;
            }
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

  List<Meeting> _parseCachedMeetings(List<dynamic> rows) {
    final meetings = <Meeting>[];
    for (final raw in rows) {
      try {
        meetings.add(Meeting.fromJson(Map<String, dynamic>.from(raw)));
      } catch (_) {
        _cacheNeedsRepair = true;
      }
    }
    return meetings;
  }

  Future<void> _loadSavedPage(
      MeetingsLoaded current, Emitter<MeetingsState> emit,
      {required bool onlyWhileVisible}) async {
    final generation = _generation;
    final loading = current.copyWith(
        isLoadingMore: true, refreshError: current.refreshError);
    emit(loading);
    bool active() =>
        _active &&
        !emit.isDone &&
        generation == _generation &&
        identical(state, loading);
    try {
      final legacy = _legacyTail;
      final page = legacy.isNotEmpty
          ? legacy.take(HistorySnapshotPages.pageSize).toList()
          : await _pages.readPage(_index!, _nextSavedPage);
      if (!active()) return;
      if (onlyWhileVisible && !_visible) {
        emit(current);
        return;
      }
      if (page == null) {
        throw const FormatException('Missing saved meeting page.');
      }
      final meetings = _parseCachedMeetings(page);
      if (legacy.isNotEmpty) {
        _legacyTail = legacy.skip(HistorySnapshotPages.pageSize);
      } else {
        _nextSavedPage++;
      }
      final seen = current.meetings.map((meeting) => meeting.id).toSet();
      emit(current.copyWith(
          meetings: [
            ...current.meetings,
            ...meetings.where((m) => seen.add(m.id))
          ],
          hasMore: hasSavedPage || current.nextLink != null,
          isLoadingMore: false,
          refreshError: current.refreshError));
    } catch (_) {
      if (active()) {
        emit(current.copyWith(
            paginationError: 'Could not read more saved meetings.',
            refreshError: current.refreshError));
      }
    }
  }

  Future<void> _cacheMeetings(List<Meeting> meetings, String? nextLink,
      {bool append = false,
      required int generation,
      required int fetchedAt,
      required String queryDay}) {
    final write = _cacheWrites.then((_) async {
      if (!_active || generation != _generation) return;
      if (_meetings == null) return;
      final written = await _pages.write(
          meetings.map((meeting) => meeting.toJson()),
          {'next': nextLink, 'fetchedAt': fetchedAt, 'day': queryDay},
          previous: append ? _index : null,
          isCurrent: () => _active && generation == _generation);
      if (!_active || generation != _generation) return;
      _index = written;
      _nextSavedPage = written.keys.length;
      _hasSavedSnapshot = nextLink == null || written.keys.isNotEmpty;
      _replaceWhenComplete = false;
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
