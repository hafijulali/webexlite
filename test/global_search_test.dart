import 'dart:async';
import 'dart:io';

import 'package:dio/dio.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:hive_ce/hive.dart';
import 'package:packer/logging/logging.dart';
import 'package:packer/network/apiclient.dart';
import 'package:webexapis/webexapis.dart';
import 'package:webexlite/init.dart' as app;
import 'package:webexlite/screens/search_page/bloc/search_bloc.dart';
import 'package:webexlite/screens/search_page/bloc/search_event.dart';
import 'package:webexlite/screens/search_page/bloc/search_state.dart';
import 'package:webexlite/screens/search_page/search_session.dart';

class _Logger implements PackerLogger {
  @override
  dynamic noSuchMethod(Invocation invocation) => Future<void>.value();
}

class _Client implements DioApiClient {
  final dio = Dio(BaseOptions(baseUrl: 'https://webexapis.com/v1'));
  final calls = <String>[];
  Future<Response<dynamic>> Function(String, Map<String, dynamic>)? response;
  @override
  BaseOptions get options => dio.options;
  @override
  Interceptors get interceptors => dio.interceptors;
  @override
  Future<Response<dynamic>> get(String url,
      {Map<String, String>? headers,
      Object? data,
      Map<String, dynamic>? queryParams,
      Options? options}) async {
    calls.add('$url ${queryParams ?? {}}');
    return response != null
        ? await response!(url, queryParams ?? {})
        : page([]);
  }

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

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
    app.roomsDatabase = await Hive.openBox('rooms');
    app.peopleDatabase = await Hive.openBox('people');
    app.messagesDatabase = await Hive.openBox('messages');
    app.searchDatabase = await Hive.openBox('search');
    client = _Client();
    bloc = SearchBloc(
        webexApis: WebexApis(logger: _Logger(), customApiClient: client));
  });
  tearDown(() async {
    await bloc.close();
    await Hive.close();
    app.roomsDatabase =
        app.peopleDatabase = app.messagesDatabase = app.searchDatabase = null;
    await temp.delete(recursive: true);
  });

  Future<SearchLoaded> search(String query) async {
    final loaded = bloc.stream.firstWhere(
        (s) => s is SearchLoaded && s.query == query && !s.isRefreshing);
    bloc.add(PerformSearch(query));
    return await loaded.timeout(const Duration(seconds: 3)) as SearchLoaded;
  }

  Future<SearchLoaded> more() async {
    bloc.add(const LoadMoreSearchResults());
    await Future<void>.delayed(const Duration(milliseconds: 30));
    return bloc.state as SearchLoaded;
  }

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
      final result = await search('Needle');
      expect(result.results.map((r) => r.data['id']),
          ['good-person', 'bad-attachment', 'good-message']);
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
    final loaded = bloc.stream.firstWhere((s) => s is SearchLoaded);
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
    final loaded = bloc.stream.firstWhere((s) => s is SearchLoaded);
    bloc.add(const PerformSearch('needle'));
    final state =
        await loaded.timeout(const Duration(milliseconds: 150)) as SearchLoaded;
    expect(state.results.map((r) => r.type), ['person', 'message']);
    await Future<void>.delayed(const Duration(milliseconds: 400));
    expect((bloc.state as SearchLoaded).results.length, 2);
    expect((bloc.state as SearchLoaded).incomplete, isTrue);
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
    expect(first.results.first.data['title'], 'Needle refreshed');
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
              'https://webexapis.com/v1$url?cursor=${cursor == null ? '1' : '2'}');
    };
    expect((await search('Needle')).results.length, 2);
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
    final first = await search('Needle');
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
    bloc.add(const PerformSearch('Needle'));
    final first =
        await loaded.timeout(const Duration(seconds: 3)) as SearchLoaded;
    expect(first.results.single.data['id'], 'r');
    expect(first.isRefreshing, isTrue);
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
    final state = await search('Needle');
    expect(state.results.single.data['id'], 'm');
    expect(client.calls.where((c) => c.startsWith('/messages')).length, 1);
  });

  test('malformed cached emails do not break otherwise usable local results',
      () async {
    await app.peopleDatabase!.put('bad', {'id': 'bad', 'emails': 12});
    await app.peopleDatabase!
        .put('good', {'id': 'good', 'displayName': 'Needle person'});
    final state = await search('Needle');
    expect(state.results.single.data['id'], 'good');
  });

  test('refreshed known IDs that no longer match remove their stale cached hit',
      () async {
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
    expect((await search('Needle')).results, isEmpty);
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
      WebexApis(logger: _Logger(), customApiClient: client),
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
    bloc.add(const PerformSearch('old'));
    await Future<void>.delayed(const Duration(milliseconds: 350));
    await search('new');
    pending.complete(page([
      {'id': 'stale', 'displayName': 'old'}
    ]));
    await Future<void>.delayed(const Duration(milliseconds: 20));
    expect((bloc.state as SearchLoaded).query, 'new');
    expect(app.searchDatabase!.get('old'), isNull);
    final account = app.currentAccountGeneration;
    app.currentAccountGeneration++;
    bloc.add(const PerformSearch('blocked'));
    await Future<void>.delayed(Duration.zero);
    expect((bloc.state as SearchLoaded).query, 'new');
    app.currentAccountGeneration = account;
  });

  test('rejects foreign pagination links without issuing a request', () async {
    client.response = (url, _) async => url == '/rooms'
        ? page([], next: 'https://elsewhere.invalid/v1/rooms?cursor=secret')
        : page([]);
    await search('Needle');
    final calls = client.calls.length;
    final state = await more();
    expect(state.incomplete, isTrue);
    expect(client.calls.length, calls);
  });
}
