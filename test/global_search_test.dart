import 'dart:async';
import 'dart:io';
import 'dart:convert';

import 'package:dio/dio.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:hive_ce/hive.dart';
import 'package:webexapis/core/apicontract.dart';
import 'package:webexlite/core/services/app_logging.dart';
import 'package:webexlite/core/services/webex_rest_transport.dart';
import 'package:webexlite/core/services/room_inbox_cache.dart';
import 'package:webexapis/webexapis.dart';
import 'package:webexlite/init.dart' as app;
import 'package:webexlite/screens/search_page/bloc/search_bloc.dart';
import 'package:webexlite/screens/search_page/bloc/search_event.dart';
import 'package:webexlite/screens/search_page/bloc/search_state.dart';
import 'package:webexlite/screens/search_page/search_session.dart';

class _Client implements HttpClientAdapter {
  final calls = <String>[];
  Future<Response<dynamic>> Function(String, Map<String, dynamic>)? response;

  @override
  Future<ResponseBody> fetch(RequestOptions options, Stream<Uint8List>? body,
      Future<void>? cancelFuture) async {
    final path = options.uri.path.substring('/v1'.length);
    calls.add('$path ${options.uri.queryParameters}');
    final res = await (response?.call(path, options.uri.queryParameters) ??
        Future.value(page([])));
    return ResponseBody.fromString(jsonEncode(res.data), 200, headers: {
      Headers.contentTypeHeader: [Headers.jsonContentType],
      ...res.headers.map,
    });
  }

  @override
  void close({bool force = false}) {}
}

WebexApis _fixtureApi(_Client client) => createWebexRestApi(
    token: Token(
        accessToken: 'synthetic',
        refreshToken: '',
        expiresIn: DateTime.now().add(const Duration(hours: 1))),
    dio: createWebexRestDio(adapter: client));

Response<dynamic> page(List<dynamic> items, {String? next}) => Response(
    requestOptions: RequestOptions(),
    data: {'items': items},
    headers: Headers.fromMap({
      if (next != null) 'link': ['<$next>; rel="next"']
    }));

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  late Directory temp;
  late _Client client;
  late SearchBloc bloc;
  setUp(() async {
    temp = await Directory.systemTemp.createTemp('global-search-');
    Hive.init(temp.path);
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(
            const MethodChannel('plugins.flutter.io/path_provider'),
            (_) async => temp.path);
    app.roomsDatabase = await Hive.openBox('rooms');
    app.peopleDatabase = await Hive.openBox('people');
    app.messagesDatabase = await Hive.openBox('messages');
    app.searchDatabase = await Hive.openBox('search');
    app.blockDatabase = await Hive.openBox<dynamic>('blocks');
    client = _Client();
    bloc = SearchBloc(webexApis: _fixtureApi(client));
  });
  tearDown(() async {
    await bloc.close();
    await Hive.close();
    app.blockDatabase = null;
    app.roomsDatabase =
        app.peopleDatabase = app.messagesDatabase = app.searchDatabase = null;
    await temp.delete(recursive: true);
  });

  Future<SearchLoaded> search(String query,
      {bool findExactRoom = false}) async {
    final loaded = bloc.stream.firstWhere(
        (s) => s is SearchLoaded && s.query == query && !s.isRefreshing);
    bloc.add(PerformSearch(query, findExactRoom: findExactRoom));
    return await loaded.timeout(const Duration(seconds: 3)) as SearchLoaded;
  }

  Future<SearchLoaded> more() async {
    final settled =
        bloc.stream.firstWhere((s) => s is SearchLoaded && !s.isLoadingMore);
    bloc.add(const LoadMoreSearchResults());
    return await settled.timeout(const Duration(seconds: 3)) as SearchLoaded;
  }

  test(
      'mentions request filters on the signed-in user and returns the jump target',
      () async {
    client.response = (path, params) async {
      expect(path, '/messages');
      expect(params['roomId'], 'uncached');
      expect(params['mentionedPeople'], 'me');
      expect(params['max'], '1');
      return page([
        {
          'id': 'mention',
          'roomId': 'uncached',
          'created': '2026-12-20T10:00:00Z'
        }
      ]);
    };
    final reader = _fixtureApi(client) as WebexMentionReader;
    expect((await reader.latestMention('uncached', CancelToken()))?['id'],
        'mention');
  });

  test(
      'submitted search finds and prioritizes an exact team room on a later page',
      () async {
    await app.roomsDatabase!.put('rooms', [
      for (var i = 0; i < 12; i++)
        {'id': 'partial-$i', 'title': 'Data $i', 'type': 'group'},
    ]);
    client.response = (path, params) async => params['cursor'] == 'later'
        ? page([
            {'id': 'exact', 'title': 'DATA', 'type': 'group', 'teamId': 'team'}
          ], next: 'https://webexapis.com/v1/rooms?cursor=unused')
        : page([], next: 'https://webexapis.com/v1/rooms?cursor=later');

    final result = await search('Data', findExactRoom: true);
    expect(result.results.first.data['id'], 'exact');
    expect(client.calls.length, 2);
    expect(client.calls.every((call) => call.startsWith('/rooms ')), isTrue);
    expect(result.hasMore, isTrue);
  });

  test('debug trace records a cache miss and a match on a later Webex page',
      () async {
    var debugEnabled = true;
    final logger = await createAppLogger(debugEnabled: () => debugEnabled);
    app.logger = logger;
    try {
      const query = 'private-fixture-room';
      const id = 'private-fixture-id';
      client.response = (path, params) async {
        if (path != '/rooms') return page([]);
        return params['cursor'] == 'later'
            ? page([
                {'id': id, 'title': query, 'type': 'group'}
              ])
            : page([], next: 'https://webexapis.com/v1/rooms?cursor=later');
      };

      expect((await search(query)).results, isEmpty);
      expect(client.calls, isEmpty);
      expect((await more()).results, isEmpty);
      expect((await more()).results.map((row) => row.data['id']), contains(id));
      await logger.log('Search test finished');
      final log = await logger.logFile.readAsString();
      expect(log, contains('roomMatches=0 exactRoomMatch=false'));
      expect(log, contains('webexAvailable=true'));
      expect(log, contains('source=room continuation=false rows=0'));
      expect(
          log, contains('source=room continuation=true rows=1 newResults=1'));
      expect(log, isNot(contains(query)));
      expect(log, isNot(contains(id)));
    } finally {
      debugEnabled = false;
      app.logger = null;
      logger.dispose();
    }
  });

  test('blocking hides cached and API search results and unblock restores them',
      () async {
    final room = {'id': 'blocked', 'title': 'Needle room', 'type': 'group'};
    final cached = {
      'id': 'cached',
      'roomId': 'blocked',
      'text': 'Needle cached'
    };
    final remote = {
      'id': 'remote',
      'roomId': 'blocked',
      'text': 'Needle remote'
    };
    await app.roomsDatabase!.put('rooms', [room]);
    await app.messagesDatabase!.put('blocked', [cached]);
    client.response = (path, params) async => page(path == '/rooms'
        ? [room]
        : path == '/messages'
            ? [remote]
            : []);

    Future<SearchLoaded> changed() async => await bloc.stream
        .where((state) => state is SearchLoaded)
        .first
        .timeout(const Duration(seconds: 3)) as SearchLoaded;

    expect((await search('Needle')).results.map((r) => r.data['id']),
        containsAll(['blocked', 'cached']));
    expect((await more()).results.map((r) => r.data['id']), contains('remote'));

    final hidden = changed();
    await app.blockDatabase!.put('blocked', '');
    expect((await hidden).results, isEmpty);
    expect((await search('Needle')).results, isEmpty);
    expect((await more()).results, isEmpty);

    final restored = changed();
    await app.blockDatabase!.delete('blocked');
    expect((await restored).results.map((r) => r.data['id']),
        containsAll(['blocked', 'cached', 'remote']));
    expect(app.messagesDatabase!.get('blocked'), [cached]);
  });

  for (final cached in [true, false]) {
    test(
        '${cached ? 'cached' : 'remote'} malformed search rows cannot reach UI casts',
        () async {
      final people = [
        {
          'id': 'bad-person',
          'displayName': 123,
          'emails': ['needle@example.com']
        },
        {'id': 'good-person', 'displayName': 'Needle person'},
      ];
      final messages = [
        {'id': 'bad-text', 'roomId': 'r', 'text': 123, 'markdown': 'Needle'},
        {
          'id': 'bad-attachment',
          'roomId': 'r',
          'text': 'Needle',
          'attachments': 'bad'
        },
        {'id': 'good-message', 'roomId': 'r', 'text': 'Needle message'},
      ];
      if (cached) {
        for (final row in people) {
          await app.peopleDatabase!.put(row['id'], row);
        }
        await app.messagesDatabase!.put('r', messages);
      }
      client.response = (url, _) async => page(switch (url) {
            '/rooms' => [
                {'id': 'r', 'title': 'Other room'}
              ],
            '/people' => cached ? [] : people,
            '/messages' => cached ? [] : messages,
            _ => [],
          });
      final local = await search('Needle');
      if (cached) {
        expect(local.results.map((r) => r.data['id']),
            ['good-person', 'bad-attachment', 'good-message']);
      } else {
        final remote = await more();
        expect(remote.results, isEmpty);
        expect(remote.incomplete, isTrue);
      }
    });
  }

  test('matching AdaptiveCard text survives unsupported optional card fields',
      () async {
    await app.messagesDatabase!.put('r', [
      for (var i = 0; i < 3; i++)
        {
          'id': 'card-$i',
          'roomId': 'r',
          'text': 'Needle card $i',
          'attachments': [
            {
              'contentType': 'application/vnd.microsoft.card.adaptive',
              'content': {
                'type': 'AdaptiveCard',
                'version': '1.2',
                'body': [
                  if (i == 1)
                    {'type': 'Input.ChoiceSet', 'id': 'choice', 'choices': []}
                  else
                    {'type': 'TextBlock', 'text': 'Card text'},
                ],
                if (i != 0)
                  'actions': [
                    {'type': 'Action.Submit', 'title': 'Submit', 'data': {}}
                  ],
              }
            }
          ],
        }
    ]);
    expect((await search('Needle')).results.map((r) => r.data['id']),
        ['card-0', 'card-1', 'card-2']);
  });

  test(
      'message search decodes Adaptive Cards on initial and continuation pages',
      () async {
    await app.roomsDatabase!.put('rooms', [
      {'id': 'fixture-room', 'title': 'Elsewhere', 'type': 'group'},
    ]);
    final card = {
      'contentType': 'application/vnd.microsoft.card.adaptive',
      'content': {
        'type': 'AdaptiveCard',
        'version': '1.2',
        'body': [
          {'type': 'TextBlock', 'text': 'Synthetic card body'},
        ],
      },
    };
    Map<String, Object> message(String id, Object attachments) => {
          'id': id,
          'roomId': 'fixture-room',
          'text': 'Needle $id',
          'attachments': attachments,
        };
    String next(String cursor) =>
        'https://webexapis.com/v1/messages?roomId=fixture-room&cursor=$cursor';

    client.response = (path, parameters) async {
      if (path != '/messages') return page([]);
      return switch (parameters['cursor']) {
        'second' => page([
            message('first', [card]),
            message('second', [card]),
          ], next: next('malformed')),
        'malformed' => page([
            // A different attachment shape must still fail SDK validation.
            message('bad', 'not an attachment list'),
          ]),
        _ => page([
            message('first', [card]),
          ], next: next('second')),
      };
    };

    expect((await search('Needle')).results, isEmpty);
    final first = await more();
    expect(first.incomplete, isFalse);
    expect(first.results.map((result) => result.data['id']), ['first']);

    final second = await more();
    expect(second.incomplete, isFalse);
    expect(
        second.results.map((result) => result.data['id']), ['first', 'second']);

    final malformed = await more();
    expect(malformed.incomplete, isTrue);
    expect(malformed.results.map((result) => result.data['id']),
        ['first', 'second']);
    expect(client.calls.where((call) => call.startsWith('/messages')),
        hasLength(3));
  });

  test('first ten local matches appear before debounce or any API completion',
      () async {
    await app.roomsDatabase!.put(
        'rooms',
        List.generate(12,
            (i) => {'id': 'r$i', 'title': 'Needle room $i', 'type': 'group'}));
    await app.peopleDatabase!
        .put('someone', {'id': 'p', 'displayName': 'Needle Person'});
    await app.messagesDatabase!.put('r0', [
      {'id': 'm', 'roomId': 'r0', 'text': 'Needle message'}
    ]);
    final pending = Completer<Response<dynamic>>();
    client.response = (_, __) => pending.future;
    final loaded = bloc.stream
        .firstWhere((s) => s is SearchLoaded && s.results.isNotEmpty);
    bloc.add(const PerformSearch('needle'));
    final state =
        await loaded.timeout(const Duration(milliseconds: 150)) as SearchLoaded;
    expect(state.results.length, 10);
    expect(client.calls, isEmpty);
    pending.complete(page([]));
  });

  test('local people and messages match without a previous exact query cache',
      () async {
    await app.roomsDatabase!.put('rooms', [
      {'id': 'r', 'title': 'Other room'}
    ]);
    await app.peopleDatabase!
        .put('email', {'id': 'p', 'displayName': 'Needle Person'});
    await app.messagesDatabase!.put('r', [
      {'id': 'm', 'roomId': 'r', 'text': 'Needle message'}
    ]);
    client.response = (_, __) async => throw StateError('offline');
    final state = await search('needle');
    expect(state.results.map((r) => r.type), ['person', 'message']);
    await Future<void>.delayed(const Duration(milliseconds: 400));
    expect((bloc.state as SearchLoaded).results.length, 2);
    expect((bloc.state as SearchLoaded).incomplete, isFalse);
    expect(client.calls, isEmpty);
    expect((await more()).incomplete, isTrue);
  });

  test(
      'keeps overflow and dedupes by type and ID without reshuffling visible hits',
      () async {
    await app.roomsDatabase!.put('rooms',
        List.generate(15, (i) => {'id': '$i', 'title': 'Needle local $i'}));
    client.response = (url, _) async => url == '/rooms'
        ? page([
            {'id': '0', 'title': 'Needle refreshed'},
            {'id': 'remote', 'title': 'Needle remote'}
          ])
        : url == '/people'
            ? page([
                {'id': '0', 'displayName': 'Needle person'}
              ])
            : page([]);
    final first = await search('Needle');
    expect(first.results.length, 10);
    expect(first.results.first.data['title'], 'Needle local 0');
    final next = await more();
    expect(next.results.length, 17);
    expect(next.results.map((r) => '${r.type}:${r.data['id']}').toSet().length,
        17);
    expect(next.results.take(10).map((r) => r.data['id']),
        first.results.map((r) => r.data['id']));
  });

  test('room and people pages keep raw cursors through a nonmatching page',
      () async {
    client.response = (url, params) async {
      if (url == '/messages') return page([]);
      final cursor = params['cursor'];
      if (cursor == '2') {
        return page([
          url == '/rooms'
              ? {'id': 'r2', 'title': 'Needle last'}
              : {'id': 'p2', 'displayName': 'Needle last person'}
        ]);
      }
      final rows = cursor == null
          ? [
              url == '/rooms'
                  ? {'id': 'r0', 'title': 'Needle first'}
                  : {'id': 'p0', 'displayName': 'Needle first person'}
            ]
          : <dynamic>[];
      return page(rows,
          next:
              'https://webexapis.com/v1$url?cursor=${cursor == null ? '1' : '2'}${url == '/people' ? '&displayName=Needle' : ''}');
    };
    expect((await search('Needle')).results, isEmpty);
    expect((await more()).results.length, 2);
    final middle = await more();
    expect(middle.results.length, 2);
    expect(middle.hasMore, isTrue);
    final last = await more();
    expect(last.results.map((r) => r.data['id']), ['r0', 'p0', 'r2', 'p2']);
  });

  test('a sparse first page reveals only ten new matches from the next page',
      () async {
    client.response = (url, params) async {
      if (url != '/rooms') return page([]);
      if (params['cursor'] == null) {
        return page([], next: 'https://webexapis.com/v1/rooms?cursor=next');
      }
      return page(
          List.generate(25, (i) => {'id': 'r$i', 'title': 'Needle $i'}));
    };
    expect((await search('Needle')).results, isEmpty);
    expect((await more()).results, isEmpty);
    expect((await more()).results.length, 10);
  });

  test('message scanning is bounded and advances a nonmatching raw page',
      () async {
    await app.roomsDatabase!.put('rooms', [
      {'id': 'r', 'title': 'Other'}
    ]);
    client.response = (url, params) async {
      if (url != '/messages') return page([]);
      if (params['cursor'] == 'old') {
        return page([
          {'id': 'hit', 'roomId': 'r', 'text': 'Needle older'}
        ]);
      }
      return page([
        {'id': 'miss', 'roomId': 'r', 'text': 'unrelated'}
      ], next: 'https://webexapis.com/v1/messages?roomId=r&cursor=old');
    };
    await search('Needle');
    final first = await more();
    expect(first.results, isEmpty);
    expect(first.hasMore, isTrue);
    expect(client.calls.where((c) => c.startsWith('/messages')).length, 1);
    final next = await more();
    expect(next.results.single.data['id'], 'hit');
    expect(next.results.single.data['roomType'], 'group');
    expect(next.results.single.data['roomTitle'], 'Other');
  });

  test('fast sources publish while slow people refresh is still pending',
      () async {
    final pending = Completer<Response<dynamic>>();
    client.response = (url, _) async => url == '/people'
        ? await pending.future
        : page([
            {'id': 'r', 'title': 'Needle fast'}
          ]);
    final loaded = bloc.stream
        .firstWhere((s) => s is SearchLoaded && s.results.isNotEmpty);
    await search('Needle');
    bloc.add(const LoadMoreSearchResults());
    final first =
        await loaded.timeout(const Duration(seconds: 3)) as SearchLoaded;
    expect(first.results.single.data['id'], 'r');
    expect(first.isLoadingMore, isTrue);
    pending.complete(page([]));
  });

  test('an uncached query searches messages in its first discovered rooms',
      () async {
    client.response = (url, params) async => switch (url) {
          '/rooms' => page([
              {'id': 'r', 'title': 'Other room'}
            ]),
          '/messages' => page([
              {'id': 'm', 'roomId': 'r', 'text': 'Needle remote'}
            ]),
          _ => page([]),
        };
    await search('Needle');
    final state = await more();
    expect(state.results.single.data['id'], 'm');
    expect(client.calls.where((c) => c.startsWith('/messages')).length, 1);
  });

  test('indexed eager direct and group rooms are available with zero requests',
      () async {
    await app.roomsDatabase!.putAll({
      RoomInboxCache.fullRoomKey('direct'): {
        'id': 'direct',
        'type': 'direct',
        'title': 'Maya',
      },
      RoomInboxCache.fullRoomKey('space'): {
        'id': 'space',
        'type': 'group',
        'title': 'Maya',
      },
    });
    await app.messagesDatabase!.put('direct', [
      {'id': 'message', 'roomId': 'direct', 'text': 'Maya wrote this'}
    ]);
    final state = await search('maya');
    expect(
        state.results.map((r) => r.data['id']), ['direct', 'space', 'message']);
    expect(state.results.last.data['roomType'], 'direct');
    expect(client.calls, isEmpty);
  });

  test('retry fetches only the failed source and preserves local results',
      () async {
    await app.roomsDatabase!.put('rooms', [
      {'id': 'local', 'type': 'direct', 'title': 'Maya'}
    ]);
    var failed = false;
    client.response = (url, _) async {
      if (url == '/people' && !failed) {
        failed = true;
        throw StateError('offline');
      }
      return url == '/people'
          ? page([
              {'id': 'person', 'displayName': 'Maya'}
            ])
          : page([]);
    };
    await search('Maya');
    expect((await more()).results.single.data['id'], 'local');
    expect((bloc.state as SearchLoaded).incomplete, isTrue);
    client.calls.clear();
    final result = await more();
    expect(result.results.map((r) => r.data['id']), ['local', 'person']);
    expect(result.incomplete, isFalse);
    expect(client.calls.single, startsWith('/people'));
  });

  test('malformed cached emails do not break otherwise usable local results',
      () async {
    await app.peopleDatabase!.put('bad', {'id': 'bad', 'emails': 12});
    await app.peopleDatabase!
        .put('good', {'id': 'good', 'displayName': 'Needle person'});
    final state = await search('Needle');
    expect(state.results.single.data['id'], 'good');
  });

  test('remote pages preserve the cached prefix', () async {
    await app.roomsDatabase!.put('rooms', [
      {'id': 'r', 'title': 'Needle old room'}
    ]);
    await app.peopleDatabase!
        .put('p', {'id': 'p', 'displayName': 'Needle old person'});
    await app.messagesDatabase!.put('r', [
      {'id': 'm', 'roomId': 'r', 'text': 'Needle old message'}
    ]);
    client.response = (url, _) async => page([
          switch (url) {
            '/rooms' => {'id': 'r', 'title': 'Renamed'},
            '/people' => {'id': 'p', 'displayName': 'Renamed'},
            _ => {'id': 'm', 'roomId': 'r', 'text': 'Edited'},
          }
        ]);
    expect((await search('Needle')).results, hasLength(3));
    expect((await more()).results, hasLength(3));
  });

  test('late lazy history cannot resurrect an edit or overwrite REST',
      () async {
    await app.roomsDatabase!.put('rooms', [
      {'id': 'r', 'title': 'Room'}
    ]);
    client.response = (url, _) async => page(url == '/messages'
        ? [
            {'id': 'removed', 'roomId': 'r', 'text': 'Edited'},
            {'id': 'kept', 'roomId': 'r', 'text': 'Needle new'},
          ]
        : []);
    final session = SearchSession(
      _fixtureApi(client),
      'Needle',
      isCurrent: () => true,
      rooms: app.roomsDatabase,
    );
    final late = Completer<dynamic>();
    final hydration =
        session.loadCachedMessages(Stream.fromFuture(late.future), () {});
    await session.refresh(() {});
    late.complete([
      {'id': 'removed', 'roomId': 'r', 'text': 'Needle stale'},
      {'id': 'kept', 'roomId': 'r', 'text': 'Needle old'},
      {'id': 'local', 'roomId': 'r', 'text': 'Needle local only'},
    ]);
    await hydration;
    expect(session.results.map((row) => row.data['text']),
        ['Needle new', 'Needle local only']);
  });

  test('stale query and account results cannot publish or persist', () async {
    final pending = Completer<Response<dynamic>>();
    client.response = (url, params) async {
      if (url == '/people' && params['displayName'] == 'old') {
        return pending.future;
      }
      return page([]);
    };
    await search('old');
    bloc.add(const LoadMoreSearchResults());
    await Future<void>.delayed(const Duration(milliseconds: 40));
    await search('new');
    pending.complete(page([
      {'id': 'stale', 'displayName': 'old'}
    ]));
    await Future<void>.delayed(const Duration(milliseconds: 20));
    expect((bloc.state as SearchLoaded).query, 'new');
    expect(app.searchDatabase!.get('old'), isEmpty);
    final account = app.currentAccountGeneration;
    app.currentAccountGeneration++;
    bloc.add(const PerformSearch('blocked'));
    await Future<void>.delayed(Duration.zero);
    expect((bloc.state as SearchLoaded).query, 'new');
    app.currentAccountGeneration = account;
  });

  for (final restore in [false, true]) {
    test(
        'a pending page is ignored after ${restore ? 'restore' : 'account switch'}',
        () async {
      final requestStarted = Completer<void>();
      final pending = Completer<Response<dynamic>>();
      client.response = (path, _) async {
        if (path != '/people') return page([]);
        requestStarted.complete();
        return pending.future;
      };
      await search('Maya');
      bloc.add(const LoadMoreSearchResults());
      await requestStarted.future.timeout(const Duration(seconds: 3));
      final account = app.currentAccountGeneration;
      if (restore) {
        app.databaseRestoreInProgress.value = true;
        app.databaseRestoreInProgress.value = false;
      } else {
        app.currentAccountGeneration++;
      }
      try {
        pending.complete(page([
          {'id': 'obsolete', 'displayName': 'Maya'}
        ]));
        await Future<void>.delayed(const Duration(milliseconds: 40));
        expect((bloc.state as SearchLoaded).results, isEmpty);
        expect(app.searchDatabase!.get('maya'), isEmpty);
      } finally {
        app.currentAccountGeneration = account;
      }
    });
  }

  test('rejects foreign pagination links without issuing a request', () async {
    client.response = (url, _) async => url == '/rooms'
        ? page([], next: 'https://elsewhere.invalid/v1/rooms?cursor=secret')
        : page([]);
    await search('Needle');
    final calls = client.calls.length;
    final state = await more();
    expect(state.incomplete, isTrue);
    expect(client.calls.length, calls + 2);
    expect(client.calls.every((call) => !call.contains('secret')), isTrue);
  });
}
