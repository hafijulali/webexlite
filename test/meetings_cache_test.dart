@TestOn('vm')
library;

import 'dart:async';
import 'dart:io';

import 'package:dio/dio.dart';
import 'package:flutter/services.dart';
import 'package:flutter_bloc/flutter_bloc.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:hive_ce/hive.dart';
import 'package:packer/logging/logging.dart';
import 'package:packer/network/apiclient.dart';
import 'package:webexapis/webexapis.dart';
import 'package:webexlite/init.dart' as app;
import 'package:webexlite/screens/meetings_page/bloc/meetings_bloc.dart';
import 'package:webexlite/screens/meetings_page/bloc/meetings_event.dart';
import 'package:webexlite/screens/meetings_page/bloc/meetings_state.dart';

Map<String, dynamic> _meeting(String id) => {
      'id': id,
      'title': id,
      'start': '2026-12-01T10:00:00Z',
      'end': '2026-12-01T11:00:00Z',
    };

class _Api extends Fake implements WebexApis {
  int loads = 0;
  final initialLinks = <Uri>[];
  final freshRequested = Completer<void>();
  final freshResponse = Completer<Map<String, dynamic>>();
  Object? pageError;
  Future<Map<String, dynamic>> Function()? pageResponse;

  @override
  Future<Map<String, dynamic>> getMeetings({int max = 10}) {
    loads++;
    freshRequested.complete();
    return freshResponse.future;
  }

  @override
  Future<Map<String, dynamic>> getMeetingsFromLink(String link) async {
    final uri = Uri.parse(link);
    if (uri.queryParameters['meetingType'] == 'scheduledMeeting') {
      initialLinks.add(uri);
      loads++;
      freshRequested.complete();
      return freshResponse.future;
    }
    if (pageError != null) throw pageError!;
    if (pageResponse != null) return pageResponse!();
    return {
      'items': [_meeting('old-page')],
      'nextLink': 'old-next',
    };
  }
}

class _Logger extends Fake implements PackerLogger {
  final errors = <Map<String, dynamic>>[];

  @override
  Future<void> debug(String message,
      {String? source,
      Map<String, dynamic>? extra,
      Map<String, String>? tags}) async {}

  @override
  Future<void> error(String message,
      {String? source,
      StackTrace? stackTrace,
      Map<String, dynamic>? extra,
      Map<String, String>? tags}) async {
    errors.add({'message': message, 'extra': extra});
  }
}

class _CompletionObserver extends BlocObserver {
  final _waiting = <Object, Completer<void>>{};

  Future<void> done(Object event) =>
      (_waiting[event] = Completer<void>()).future;

  @override
  void onDone(Bloc<dynamic, dynamic> bloc, Object? event,
      [Object? error, StackTrace? stackTrace]) {
    super.onDone(bloc, event, error, stackTrace);
    _waiting.remove(event)?.complete();
  }
}

/// Exercise the real Hive payload, delaying only one write's commit boundary.
class _HeldPaginationWrite extends Fake implements Box<dynamic> {
  _HeldPaginationWrite(this.inner);

  final Box<dynamic> inner;
  final entered = Completer<void>();
  final release = Completer<void>();
  Map<dynamic, dynamic>? freshPayload;

  @override
  dynamic get(dynamic key, {dynamic defaultValue}) =>
      inner.get(key, defaultValue: defaultValue);

  @override
  bool containsKey(dynamic key) => inner.containsKey(key);

  @override
  Future<void> putAll(Map<dynamic, dynamic> entries) async {
    final ids = (entries['meetings'] as List)
        .map((item) => (item as Map)['id'])
        .toList();
    if (ids.contains('old-page')) {
      entered.complete();
      await release.future;
    }
    if (ids.contains('fresh')) freshPayload = Map.of(entries);
    await inner.putAll(entries);
  }
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  late Directory directory;
  late Box<dynamic> box;
  late _Api api;
  late _CompletionObserver observer;
  late BlocObserver previousObserver;
  MeetingsBloc? bloc;
  late int originalTimestamp;
  late _Logger log;
  PackerLogger? previousLogger;

  setUp(() async {
    directory = await Directory.systemTemp.createTemp('meetings-cache-test-');
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(
            const MethodChannel('plugins.flutter.io/path_provider'),
            (_) async => directory.path);
    Hive.init(directory.path);
    box = await Hive.openBox<dynamic>('meetings');
    originalTimestamp = DateTime.now()
        .subtract(const Duration(minutes: 20))
        .millisecondsSinceEpoch;
    await box.putAll({
      'meetings': [_meeting('old-first')],
      'meetings_next_link': 'page-two',
      'meetings_cached_at': originalTimestamp,
      'meetings_query_version': 1,
      'meetings_query_day': DateTime(
              DateTime.now().year, DateTime.now().month, DateTime.now().day)
          .toIso8601String(),
    });
    app.meetingsDatabase = box;
    app.settingsDatabase = null;
    app.maxItems = 20;
    api = _Api();
    previousLogger = app.logger;
    log = _Logger();
    app.logger = log;
    previousObserver = Bloc.observer;
    observer = _CompletionObserver();
    Bloc.observer = observer;
  });

  tearDown(() async {
    await bloc?.close();
    bloc = null;
    Bloc.observer = previousObserver;
    app.meetingsDatabase = null;
    app.settingsDatabase = null;
    app.logger = previousLogger;
    await Hive.close();
    await directory.delete(recursive: true);
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(
            const MethodChannel('plugins.flutter.io/path_provider'), null);
  });

  Future<void> dispatch(MeetingsEvent event) async {
    final done = observer.done(event);
    bloc!.add(event);
    await done.timeout(const Duration(seconds: 3));
  }

  test('expired meetings remain visible while refresh is held and offline',
      () async {
    addTearDown(() {
      if (!api.freshResponse.isCompleted) {
        api.freshResponse.complete({'items': <dynamic>[]});
      }
    });
    await box.put('meetings_cached_at', 0);
    bloc = MeetingsBloc(webexApis: api);
    final done = dispatch(const LoadMeetings());
    await api.freshRequested.future;
    expect(bloc!.state, isA<MeetingsLoaded>());
    expect((bloc!.state as MeetingsLoaded).meetings.single.id, 'old-first');
    expect((bloc!.state as MeetingsLoaded).isRefreshing, isTrue);
    expect((bloc!.state as MeetingsLoaded).isStale, isTrue);
    api.freshResponse.completeError(StateError('offline'));
    await done;
    expect(bloc!.state, isA<MeetingsLoaded>());
    expect((bloc!.state as MeetingsLoaded).meetings.single.id, 'old-first');
    expect((bloc!.state as MeetingsLoaded).refreshError, isNotNull);
    expect((bloc!.state as MeetingsLoaded).isRefreshing, isFalse);
  });

  test('malformed fresh cache keeps valid seeds but repairs through API',
      () async {
    addTearDown(() {
      if (!api.freshResponse.isCompleted) {
        api.freshResponse.complete({'items': <dynamic>[]});
      }
    });
    await box.put('meetings', [
      _meeting('old-first'),
      {'id': 42}
    ]);
    bloc = MeetingsBloc(webexApis: api);
    final done = dispatch(const LoadMeetings());
    await Future<void>.delayed(Duration.zero);
    expect(api.loads, 1);
    final seed = bloc!.state as MeetingsLoaded;
    expect(seed.meetings.single.id, 'old-first');
    expect(seed.isStale, isTrue);
    expect(seed.isRefreshing, isTrue);
    api.freshResponse.complete({
      'items': [_meeting('repaired')]
    });
    await done;
    expect((bloc!.state as MeetingsLoaded).meetings.single.id, 'repaired');
    expect((bloc!.state as MeetingsLoaded).isStale, isFalse);
  });

  test('forced refresh retains an empty cached snapshot and coalesces requests',
      () async {
    addTearDown(() {
      if (!api.freshResponse.isCompleted) {
        api.freshResponse.complete({'items': <dynamic>[]});
      }
    });
    await box.put('meetings', <dynamic>[]);
    bloc = MeetingsBloc(webexApis: api);
    await dispatch(const LoadMeetings());
    final done = bloc!.stream
        .firstWhere((state) => state is MeetingsLoaded && !state.isRefreshing);
    bloc!.add(const LoadMeetings(forceRefresh: true));
    await api.freshRequested.future;
    expect(bloc!.state, isA<MeetingsLoaded>());
    expect((bloc!.state as MeetingsLoaded).meetings, isEmpty);
    await dispatch(const LoadMeetings(forceRefresh: true));
    expect(api.loads, 1);
    api.freshResponse.completeError(StateError('offline'));
    await done;
    expect(bloc!.state, isA<MeetingsLoaded>());
  });

  test('fresh meeting response remains usable when cache persistence fails',
      () async {
    bloc = MeetingsBloc(webexApis: api);
    final done = dispatch(const LoadMeetings(forceRefresh: true));
    await api.freshRequested.future;
    await box.close();
    api.freshResponse.complete({
      'items': [_meeting('fresh')]
    });
    await done;
    expect(bloc!.state, isA<MeetingsLoaded>());
    expect((bloc!.state as MeetingsLoaded).meetings.single.id, 'fresh');
    expect(
        (bloc!.state as MeetingsLoaded).refreshError, contains('offline use'));
  });

  test('previous-day cache is visible but cannot page its old query', () async {
    addTearDown(() {
      if (!api.freshResponse.isCompleted) {
        api.freshResponse.complete({'items': <dynamic>[]});
      }
    });
    await box.put('meetings_query_day', 'previous-day');
    bloc = MeetingsBloc(webexApis: api);
    final done = dispatch(const LoadMeetings());
    await api.freshRequested.future;
    expect(bloc!.state, isA<MeetingsLoaded>());
    final cached = bloc!.state as MeetingsLoaded;
    expect(cached.meetings.single.id, 'old-first');
    expect(cached.nextLink, isNull);
    expect(cached.hasMore, isFalse);
    expect(cached.isCurrentQuery, isFalse);
    expect(cached.isStale, isTrue);
    await dispatch(const LoadMoreMeetings());
    expect(bloc!.state, same(cached));
    api.freshResponse.completeError(StateError('offline'));
    await done;
    expect(bloc!.state, isA<MeetingsLoaded>());
  });

  test('malformed refresh preserves current meeting rows', () async {
    bloc = MeetingsBloc(webexApis: api);
    await dispatch(const LoadMeetings());
    final done = dispatch(const LoadMeetings(forceRefresh: true));
    await api.freshRequested.future;
    api.freshResponse.complete({'items': 'not-a-list'});
    await done;
    expect(bloc!.state, isA<MeetingsLoaded>());
    expect((bloc!.state as MeetingsLoaded).meetings.single.id, 'old-first');
  });

  test('obsolete account refresh cannot publish or replace its meeting cache',
      () async {
    final generation = app.currentAccountGeneration;
    try {
      bloc = MeetingsBloc(webexApis: api);
      final done = dispatch(const LoadMeetings(forceRefresh: true));
      await api.freshRequested.future;
      app.currentAccountGeneration++;
      api.freshResponse.complete({
        'items': [_meeting('other')]
      });
      await done;
      expect((bloc!.state as MeetingsLoaded).meetings.single.id, 'old-first');
      expect((box.get('meetings') as List).single['id'], 'old-first');
    } finally {
      app.currentAccountGeneration = generation;
    }
  });

  for (final invalidation in ['restore', 'api', 'box']) {
    test('held meeting response is ignored after $invalidation invalidation',
        () async {
      final published = app.activeWebexApi.value;
      try {
        app.activeWebexApi.value = api;
        bloc = MeetingsBloc(webexApis: api);
        final done = dispatch(const LoadMeetings(forceRefresh: true));
        await api.freshRequested.future;
        if (invalidation == 'restore') {
          app.databaseRestoreInProgress.value = true;
        }
        if (invalidation == 'api') app.activeWebexApi.value = null;
        if (invalidation == 'box') app.meetingsDatabase = null;
        api.freshResponse.complete({
          'items': [_meeting('obsolete')]
        });
        await done;
        expect((bloc!.state as MeetingsLoaded).meetings.single.id, 'old-first');
        expect((box.get('meetings') as List).single['id'], 'old-first');
      } finally {
        app.databaseRestoreInProgress.value = false;
        app.activeWebexApi.value = published;
        app.meetingsDatabase = box;
      }
    });
  }

  test(
      'future meeting timestamps trigger revalidation rather than appearing fresh',
      () async {
    addTearDown(() {
      if (!api.freshResponse.isCompleted) {
        api.freshResponse.complete({'items': <dynamic>[]});
      }
    });
    await box.put('meetings_cached_at',
        DateTime.now().add(const Duration(days: 1)).millisecondsSinceEpoch);
    bloc = MeetingsBloc(webexApis: api);
    final done = dispatch(const LoadMeetings());
    await Future<void>.delayed(Duration.zero);
    expect(api.loads, 1);
    api.freshResponse.complete({
      'items': [_meeting('fresh')]
    });
    await done;
  });

  for (final status in [200, 400]) {
    test('real API boundary forwards guarded calendar query for HTTP $status',
        () async {
      final requests = <RequestOptions>[];
      final dio = Dio(BaseOptions(baseUrl: 'https://webexapis.com/v1'));
      dio.interceptors.add(InterceptorsWrapper(onRequest: (options, handler) {
        requests.add(options);
        handler.resolve(Response(
          requestOptions: options,
          statusCode: status,
          data: status == 200
              ? {
                  'items': [_meeting('transport')]
                }
              : {'message': 'PRIVATE_SERVER_BODY'},
        ));
      }));
      final realApi =
          WebexApis(customApiClient: DioApiClient(dio: dio), logger: log);
      bloc = MeetingsBloc(webexApis: realApi);
      await dispatch(const LoadMeetings(forceRefresh: true));

      expect(requests, hasLength(1));
      final request = requests.single;
      expect(request.uri.origin, 'https://webexapis.com');
      expect(request.uri.path, '/v1/meetings');
      expect(request.uri.queryParameters['meetingType'], 'scheduledMeeting');
      expect(
          DateTime.parse(request.uri.queryParameters['from']!).isUtc, isTrue);
      expect(DateTime.parse(request.uri.queryParameters['to']!).isUtc, isTrue);
      if (status == 200) {
        expect((bloc!.state as MeetingsLoaded).meetings.single.id, 'transport');
      } else {
        expect(
            (bloc!.state as MeetingsLoaded).refreshError, contains('HTTP 400'));
        expect((bloc!.state as MeetingsLoaded).meetings.single.id, 'old-first');
        expect(log.errors.single['extra'],
            {'exception_type': 'ApiException', 'http_status': 400});
        expect(log.errors.toString(), isNot(contains('PRIVATE_SERVER_BODY')));
      }
      dio.close();
    });
  }

  test('Dio failures retain safe type and status without request or body data',
      () async {
    bloc = MeetingsBloc(webexApis: api);
    final done = dispatch(const LoadMeetings(forceRefresh: true));
    await api.freshRequested.future;
    final request = RequestOptions(
        path: 'PRIVATE_REQUEST_PATH',
        headers: {'Authorization': 'PRIVATE_CREDENTIAL'});
    api.freshResponse.completeError(DioException(
      requestOptions: request,
      type: DioExceptionType.badResponse,
      message: 'PRIVATE_ERROR_MESSAGE',
      response: Response(
          requestOptions: request,
          statusCode: 503,
          data: 'PRIVATE_MEETING_BODY'),
    ));
    await done;
    expect((bloc!.state as MeetingsLoaded).refreshError, contains('HTTP 503'));
    expect(log.errors.single['extra'], {
      'exception_type': 'DioException',
      'dio_type': 'badResponse',
      'http_status': 503,
    });
    expect(log.errors.toString(), isNot(contains('PRIVATE_')));
  });

  test('unknown failures expose only the exception class', () async {
    bloc = MeetingsBloc(webexApis: api);
    final done = dispatch(const LoadMeetings(forceRefresh: true));
    await api.freshRequested.future;
    api.freshResponse.completeError(StateError('PRIVATE_ERROR_MESSAGE'));
    await done;
    expect((bloc!.state as MeetingsLoaded).refreshError,
        'Could not load meetings. Please try again.');
    expect(log.errors.single['extra'], {'exception_type': 'StateError'});
    expect(log.errors.toString(), isNot(contains('PRIVATE_')));
  });

  test('malformed response does not expose its server message', () async {
    api.freshResponse.complete({'message': 'PRIVATE_SERVER_BODY'});
    bloc = MeetingsBloc(webexApis: api);
    await dispatch(const LoadMeetings(forceRefresh: true));
    expect((bloc!.state as MeetingsLoaded).refreshError,
        'Could not load meetings. Please try again.');
    expect(log.errors.toString(), isNot(contains('PRIVATE_')));
  });

  test('invalid meeting diagnostics do not include the meeting payload',
      () async {
    api.freshResponse.complete({
      'items': [
        {'id': 42, 'title': 'PRIVATE_MEETING'}
      ]
    });
    bloc = MeetingsBloc(webexApis: api);
    await dispatch(const LoadMeetings(forceRefresh: true));
    expect(log.errors, hasLength(1));
    expect(log.errors.single['extra'],
        containsPair('exception_type', '_TypeError'));
    expect(log.errors.toString(), isNot(contains('PRIVATE_')));
  });

  test('missing cache still shows an initial error on network failure',
      () async {
    await box.clear();
    bloc = MeetingsBloc(webexApis: api);
    final done = dispatch(const LoadMeetings());
    await api.freshRequested.future;
    api.freshResponse.completeError(StateError('offline'));
    await done;
    expect(bloc!.state, isA<MeetingsError>());
  });

  test('pagination failures keep safe metadata without leaking exception text',
      () async {
    api.pageError = StateError('PRIVATE_PAGINATION_DATA');
    bloc = MeetingsBloc(webexApis: api);
    await dispatch(const LoadMeetings());
    await dispatch(const LoadMoreMeetings());
    expect((bloc!.state as MeetingsLoaded).paginationError,
        'Could not load more meetings.');
    expect(log.errors.single['extra'], {'exception_type': 'StateError'});
    expect(log.errors.toString(), isNot(contains('PRIVATE_')));
  });

  test('loads scheduled occurrences from local midnight for the next 30 days',
      () async {
    app.maxItems = 200;
    api.freshResponse.complete({
      'items': [_meeting('fresh')]
    });
    bloc = MeetingsBloc(webexApis: api);
    await dispatch(const LoadMeetings(forceRefresh: true));

    expect(api.initialLinks, hasLength(1));
    final query = api.initialLinks.single.queryParameters;
    final now = DateTime.now();
    final midnight = DateTime(now.year, now.month, now.day);
    expect(query['from'], midnight.toUtc().toIso8601String());
    expect(query['to'],
        DateTime(now.year, now.month, now.day + 30).toUtc().toIso8601String());
    expect(query['max'], '100');
    expect(box.get('meetings_query_version'), 1);
    expect(box.get('meetings_query_day'), midnight.toIso8601String());
  });

  test('does not reuse a fresh legacy series cache', () async {
    await box.delete('meetings_query_version');
    api.freshResponse.complete({
      'items': [_meeting('fresh')]
    });
    bloc = MeetingsBloc(webexApis: api);
    await dispatch(const LoadMeetings());

    expect(api.loads, 1);
    expect((bloc!.state as MeetingsLoaded).meetings.single.id, 'fresh');
  });

  test('does not reuse occurrences cached for a different local day', () async {
    await box.put('meetings_query_day', 'previous-day');
    api.freshResponse.complete({
      'items': [_meeting('fresh')]
    });
    bloc = MeetingsBloc(webexApis: api);
    await dispatch(const LoadMeetings());

    expect(api.loads, 1);
    expect((bloc!.state as MeetingsLoaded).meetings.single.id, 'fresh');
  });

  test('pagination preserves the accepted first-page cache timestamp',
      () async {
    bloc = MeetingsBloc(webexApis: api);
    await dispatch(const LoadMeetings());
    await dispatch(const LoadMoreMeetings());

    expect(api.loads, 0);
    expect((bloc!.state as MeetingsLoaded).meetings.map((item) => item.id),
        ['old-first', 'old-page']);
    expect(box.get('meetings_next_link'), 'old-next');
    expect(box.get('meetings_cached_at'), originalTimestamp);
  });

  test('a fresh cache load does not invalidate an in-flight meeting page',
      () async {
    final requested = Completer<void>();
    final page = Completer<Map<String, dynamic>>();
    api.pageResponse = () {
      requested.complete();
      return page.future;
    };
    bloc = MeetingsBloc(webexApis: api);
    await dispatch(const LoadMeetings());
    final more = dispatch(const LoadMoreMeetings());
    await requested.future;
    await dispatch(const LoadMeetings());
    page.complete({
      'items': [_meeting('new-page')]
    });
    await more;
    final loaded = bloc!.state as MeetingsLoaded;
    expect(loaded.isLoadingMore, isFalse);
    expect(loaded.meetings.map((m) => m.id), ['old-first', 'new-page']);
    expect(api.loads, 0);
  });

  test('a held old pagination write cannot replace a newer forced refresh',
      () async {
    final held = _HeldPaginationWrite(box);
    app.meetingsDatabase = held;
    bloc = MeetingsBloc(webexApis: api);
    await dispatch(const LoadMeetings());
    final oldDone = dispatch(const LoadMoreMeetings());
    await held.entered.future.timeout(const Duration(seconds: 3));
    late Future<void> refreshDone;
    try {
      refreshDone = dispatch(const LoadMeetings(forceRefresh: true));
      await api.freshRequested.future.timeout(const Duration(seconds: 3));
      api.freshResponse.complete({
        'items': [_meeting('fresh')],
        'nextLink': 'fresh-next',
      });
      // Let the response reach storage; a serialized writer must wait for old IO.
      await Future<void>(() {});
    } finally {
      held.release.complete();
    }
    await Future.wait([oldDone, refreshDone]);

    final loaded = bloc!.state as MeetingsLoaded;
    expect(loaded.meetings.map((item) => item.id), ['fresh']);
    expect(loaded.nextLink, 'fresh-next');
    expect((box.get('meetings') as List).map((item) => (item as Map)['id']),
        ['fresh']);
    expect(box.get('meetings_next_link'), 'fresh-next');
    expect(box.get('meetings_cached_at'),
        held.freshPayload!['meetings_cached_at']);
    expect(box.get('meetings_cached_at'), greaterThan(originalTimestamp));
  });
}
