@TestOn('vm')
library;

import 'dart:async';
import 'dart:io';

import 'package:flutter_bloc/flutter_bloc.dart';
import 'package:dio/dio.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:hive_ce/hive.dart';
import 'package:webexapis/webexapis.dart';
import 'package:webexlite/core/services/message_history_pages.dart';
import 'package:webexlite/core/services/webex_rest_transport.dart';
import 'package:webexlite/init.dart' as app;
import 'package:webexlite/screens/messages_page/bloc/messages_bloc.dart';
import 'package:webexlite/screens/messages_page/bloc/messages_event.dart';
import 'package:webexlite/screens/messages_page/bloc/messages_state.dart';
import 'package:webexlite/screens/rooms_page/bloc/rooms_bloc.dart';
import 'package:webexlite/screens/rooms_page/bloc/rooms_event.dart';
import 'package:webexlite/screens/meetings_page/bloc/meetings_bloc.dart';
import 'package:webexlite/screens/meetings_page/bloc/meetings_event.dart';
import 'package:webexlite/screens/calls_page/bloc/calls_bloc.dart';
import 'package:webexlite/screens/calls_page/bloc/calls_event.dart';
import 'package:webexlite/screens/search_page/bloc/search_bloc.dart';
import 'package:webexlite/screens/search_page/bloc/search_event.dart';

class _Api extends Fake implements WebexApis, WebexSearchReader {
  Completer<Map<String, dynamic>>? response;
  final requested = Completer<void>();
  @override
  Future<WebexSearchPage> searchPage(String resource, String query,
      {String? roomId,
      Uri? next,
      DateTime? before,
      required CancelToken cancelToken}) async {
    if (!requested.isCompleted) requested.complete();
    final data = await response?.future;
    final rows = (data?['items'] as List?)?.cast<Map<String, dynamic>>() ??
        const <Map<String, dynamic>>[];
    return (
      rows: resource == 'rooms' ? rows : <Map<String, dynamic>>[],
      next: null
    );
  }

  @override
  dynamic noSuchMethod(Invocation invocation) {
    if (const {
      #getMessages,
      #getRooms,
      #getMeetings,
      #getMeetingsFromLink,
      #getCalls,
      #search
    }.contains(invocation.memberName)) {
      if (!requested.isCompleted) requested.complete();
      return response?.future ??
          Future.value(<String, dynamic>{'items': <dynamic>[]});
    }
    return super.noSuchMethod(invocation);
  }
}

class _CompletionObserver extends BlocObserver {
  final _waiting = <(Bloc<dynamic, dynamic>, Object), Completer<void>>{};
  Future<void> done(Bloc<dynamic, dynamic> bloc, Object event) =>
      (_waiting[(bloc, event)] = Completer<void>()).future;
  @override
  void onDone(Bloc<dynamic, dynamic> bloc, Object? event,
      [Object? error, StackTrace? stackTrace]) {
    super.onDone(bloc, event, error, stackTrace);
    _waiting.remove((bloc, event))?.complete();
  }
}

/// Keep Hive's actual write semantics; hold only one completion boundary.
class _HeldWrite extends Fake implements Box<dynamic> {
  _HeldWrite(this.inner, this.key);
  final Box<dynamic> inner;
  final String key;
  final entered = Completer<void>();
  final release = Completer<void>();
  @override
  dynamic get(dynamic key, {dynamic defaultValue}) =>
      inner.get(key, defaultValue: defaultValue);
  @override
  bool containsKey(dynamic key) => inner.containsKey(key);

  @override
  Future<void> put(dynamic key, dynamic value) async {
    await inner.put(key, value);
    if (key == this.key) {
      entered.complete();
      await release.future;
    }
  }

  @override
  Future<void> flush() => inner.flush();

  @override
  Future<void> putAll(Map<dynamic, dynamic> entries) async {
    await inner.putAll(entries);
    if (entries.containsKey(key)) {
      entered.complete();
      await release.future;
    }
  }
}

void main() {
  late Directory directory;
  late Map<String, Box<dynamic>> a, b;
  late _CompletionObserver observer;
  late BlocObserver previousObserver;
  final blocs = <Bloc<dynamic, dynamic>>[];
  const stores = ['messages', 'rooms', 'meetings', 'calls', 'search', 'block'];
  void bind(Map<String, Box<dynamic>> boxes) {
    app.messagesDatabase = boxes['messages'];
    app.roomsDatabase = boxes['rooms'];
    app.meetingsDatabase = boxes['meetings'];
    app.callsDatabase = boxes['calls'];
    app.searchDatabase = boxes['search'];
    app.blockDatabase = boxes['block'];
  }

  setUp(() async {
    directory = await Directory.systemTemp.createTemp('account-bloc-storage-');
    Hive.init(directory.path);
    a = {for (final name in stores) name: await Hive.openBox('a_$name')};
    b = {for (final name in stores) name: await Hive.openBox('b_$name')};
    app.settingsDatabase = await Hive.openBox('settings');
    bind(a);
    previousObserver = Bloc.observer;
    observer = _CompletionObserver();
    Bloc.observer = observer;
  });
  tearDown(() async {
    for (final bloc in blocs) {
      await bloc.close();
    }
    blocs.clear();
    Bloc.observer = previousObserver;
    app.messagesDatabase = null;
    app.roomsDatabase = null;
    app.meetingsDatabase = null;
    app.callsDatabase = null;
    app.searchDatabase = null;
    app.blockDatabase = null;
    app.settingsDatabase = null;
    await Hive.close();
    await directory.delete(recursive: true);
  });

  final cases = <(String, Bloc<dynamic, dynamic> Function(WebexApis), Object)>[
    (
      'messages',
      (api) => MessagesBloc(webexApis: api),
      const LoadMessages('room', forceRefresh: true)
    ),
    (
      'rooms',
      (api) => RoomsBloc(webexApis: api),
      const LoadRooms(forceRefresh: true)
    ),
    (
      'meetings',
      (api) => MeetingsBloc(webexApis: api),
      const LoadMeetings(forceRefresh: true)
    ),
    (
      'calls',
      (api) => CallsBloc(webexApis: api),
      const LoadCalls(forceRefresh: true)
    ),
    (
      'search',
      (api) => SearchBloc(webexApis: api),
      const PerformSearch('query')
    ),
  ];
  for (final (name, create, event) in cases) {
    final rejectsReboundStore = name == 'calls' || name == 'meetings';
    test(
        rejectsReboundStore
            ? '$name rejects loads after its captured store is rebound'
            : '$name keeps the cache handle captured at construction',
        () async {
      final api = _Api();
      final bloc = create(api);
      blocs.add(bloc);
      bind(b);
      final done = observer.done(bloc, event);
      bloc.add(event);
      await done.timeout(const Duration(seconds: 3));
      expect(a[name]!.isNotEmpty, !rejectsReboundStore);
      expect(b[name]!.isEmpty, isTrue);
      if (rejectsReboundStore) expect(api.requested.isCompleted, isFalse);
    });
  }

  test('a held message page write cannot continue into a rebound account',
      () async {
    final held =
        _HeldWrite(a['messages']!, MessageHistoryPages.headKey('room'));
    app.messagesDatabase = held;
    final bloc = MessagesBloc(webexApis: _Api());
    blocs.add(bloc);
    final published = <MessagesState>[];
    final subscription = bloc.stream.listen(published.add);
    const event = LoadMessages('room', forceRefresh: true);
    final done = observer.done(bloc, event);
    bloc.add(event);
    await held.entered.future;
    bind(b);
    ++app.currentAccountGeneration;
    held.release.complete();
    await done.timeout(const Duration(seconds: 3));
    expect(b['messages']!.isEmpty, isTrue);
    expect(published.whereType<MessagesLoaded>(), isEmpty);
    await subscription.cancel();
  });

  for (final (name, create, event) in cases) {
    test('$name ignores a request completing after account generation changes',
        () async {
      final api = _Api()..response = Completer<Map<String, dynamic>>();
      final bloc = create(api);
      blocs.add(bloc);
      var request = event;
      if (event is PerformSearch) {
        final localDone = observer.done(bloc, event);
        bloc.add(event);
        await localDone.timeout(const Duration(seconds: 3));
        expect(api.requested.isCompleted, isFalse);
        request = const LoadMoreSearchResults();
      }
      final originalCache = a[name]!.toMap();
      final done = observer.done(bloc, request);
      bloc.add(request);
      await api.requested.future.timeout(const Duration(seconds: 3));
      final inFlightState = bloc.state;
      bind(b);
      ++app.currentAccountGeneration;
      api.response!.complete({
        'items': name == 'search'
            ? [
                {'id': 'late-result', 'title': 'query late result'}
              ]
            : <dynamic>[]
      });
      await done.timeout(const Duration(seconds: 3));
      expect(b[name]!.isEmpty, isTrue);
      expect(a[name]!.toMap(), originalCache);
      if (event is PerformSearch) expect(bloc.state, same(inFlightState));
    });
  }

  test('room block mutations retain the original account block store',
      () async {
    final bloc = RoomsBloc(webexApis: _Api());
    blocs.add(bloc);
    bind(b);
    const event = BlockRoom('room');
    final done = observer.done(bloc, event);
    bloc.add(event);
    await done.timeout(const Duration(seconds: 3));
    expect(a['block']!.containsKey('room'), isTrue);
    expect(b['block']!.isEmpty, isTrue);
  });
}
