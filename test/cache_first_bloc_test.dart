import 'dart:async';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:flutter/services.dart';
import 'package:hive_ce/hive.dart';
import 'package:packer/logging/logging.dart';
import 'package:webexapis/webexapis.dart';
import 'package:webexlite/init.dart' as app;
import 'package:webexlite/screens/messages_page/bloc/messages_bloc.dart';
import 'package:webexlite/screens/messages_page/bloc/messages_event.dart';
import 'package:webexlite/screens/messages_page/bloc/messages_state.dart';
import 'package:webexlite/screens/rooms_page/bloc/rooms_bloc.dart';
import 'package:webexlite/screens/rooms_page/bloc/rooms_event.dart';
import 'package:webexlite/screens/rooms_page/bloc/rooms_state.dart';

Map<String, dynamic> message(int id, {String text = 'match'}) => {
      'id': 'm$id',
      'roomId': 'room',
      'roomType': 'group',
      'text': text,
      'created': DateTime.utc(2026, 12, 1)
          .subtract(Duration(minutes: id))
          .toIso8601String(),
    };

class _Logger implements PackerLogger {
  @override
  dynamic noSuchMethod(Invocation invocation) => Future<void>.value();
}

class _Api extends WebexApis {
  _Api() : super(logger: _Logger());
  final requests = <String?>[];
  Future<Map<String, dynamic>> Function(String? before) messages =
      (_) async => {'items': []};
  Future<Map<String, dynamic>> Function() rooms =
      () async => {'items': [], 'nextLink': null};
  @override
  Future<Map<String, dynamic>> getMessages(
      {int max = 10, String roomId = '', String? before, String? after}) {
    requests.add(before);
    return messages(before);
  }

  @override
  Future<Map<String, dynamic>> getRooms(
          {int max = 10,
          String? teamId,
          String? type,
          String sortBy = 'lastactivity',
          String? search}) =>
      rooms();
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  late Directory directory;
  late _Api api;
  setUp(() async {
    directory = await Directory.systemTemp.createTemp('cache-first-bloc-');
    Hive.init(directory.path);
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(
            const MethodChannel('plugins.flutter.io/path_provider'),
            (call) async => Directory.systemTemp.path);
    app.maxItems = 50;
    app.messagesDatabase = await Hive.openBox('messages');
    app.roomsDatabase = await Hive.openBox('rooms');
    api = _Api();
  });
  tearDown(() async {
    await Hive.close();
    app.messagesDatabase = null;
    app.roomsDatabase = null;
    await directory.delete(recursive: true);
  });
  for (final format in ['markdown', 'html']) {
    for (final cached in [true, false]) {
      test(
          'room search matches $format-only ${cached ? 'cached' : 'remote'} messages',
          () async {
        final rich = message(1)..remove('text');
        rich[format] = format == 'markdown'
            ? '**Needle** in Markdown'
            : '<p>Needle &amp; HTML</p>';
        if (cached) await app.messagesDatabase!.put('room', [rich]);
        api.messages = (_) async => {
              'items': cached ? [] : [rich]
            };
        final bloc = MessagesBloc(webexApis: api);
        final ready = bloc.stream.firstWhere(
            (s) => s is MessagesSearchLoaded && (cached || !s.isSearching));
        bloc.add(const SearchMessages(roomId: 'room', query: 'needle'));
        final result = await ready as MessagesSearchLoaded;
        expect(result.messages.map((m) => m.id), ['m1']);
        await bloc.close();
      });
    }
  }
  test('stale messages show immediately and survive refresh failure', () async {
    await app.messagesDatabase!.putAll({
      'room': [message(1)],
      'room_cached_at': 0
    });
    final response = Completer<Map<String, dynamic>>();
    api.messages = (_) => response.future;
    final bloc = MessagesBloc(webexApis: api);
    final states = <MessagesState>[];
    final subscription = bloc.stream.listen(states.add);
    bloc.add(const LoadMessages('room'));
    await Future<void>.delayed(const Duration(milliseconds: 20));
    expect(bloc.state, isA<MessagesLoaded>());
    expect((bloc.state as MessagesLoaded).messages.single.id, 'm1');
    response.completeError(StateError('offline'));
    await Future<void>.delayed(const Duration(milliseconds: 20));
    expect(bloc.state, isA<MessagesLoaded>());
    expect(states.whereType<MessagesLoading>(), isEmpty);
    await subscription.cancel();
    await bloc.close();
  });
  test('older fetched page stays visible when persistence fails', () async {
    api.messages = (before) async => {
          'items': List.generate(before == null ? 50 : 5,
              (i) => message((before == null ? 0 : 50) + i))
        };
    final bloc = MessagesBloc(webexApis: api);
    final ready =
        bloc.stream.firstWhere((s) => s is MessagesLoaded && !s.isRefreshing);
    bloc.add(const LoadMessages('room'));
    await ready;
    await app.messagesDatabase!.close();
    final more =
        bloc.stream.firstWhere((s) => s is MessagesLoaded && !s.isLoadingMore);
    bloc.add(const LoadMoreMessages());
    await more;
    expect((bloc.state as MessagesLoaded).messages.length, 55);
    await bloc.close();
  });
  test('older page replaces a cached message with its authoritative edit',
      () async {
    await app.messagesDatabase!.put('room', [message(99, text: 'stale')]);
    api.messages = (before) async => {
          'items': List.generate(50,
              (i) => message((before == null ? 0 : 50) + i, text: 'updated'))
        };
    final bloc = MessagesBloc(webexApis: api);
    final ready =
        bloc.stream.firstWhere((s) => s is MessagesLoaded && !s.isRefreshing);
    bloc.add(const LoadMessages('room'));
    await ready;
    final more =
        bloc.stream.firstWhere((s) => s is MessagesLoaded && !s.isLoadingMore);
    bloc.add(const LoadMoreMessages());
    await more;
    expect((bloc.state as MessagesLoaded).messages.last.text, 'updated');
    await bloc.close();
  });
  test('an empty prior room does not hide the next room cache', () async {
    await app.messagesDatabase!.put('room', [message(1)]);
    final bloc = MessagesBloc(webexApis: api);
    final empty =
        bloc.stream.firstWhere((s) => s is MessagesLoaded && !s.isRefreshing);
    bloc.add(const LoadMessages('empty'));
    await empty;
    final response = Completer<Map<String, dynamic>>();
    api.messages = (_) => response.future;
    bloc.add(const LoadMessages('room'));
    await Future<void>.delayed(const Duration(milliseconds: 20));
    expect((bloc.state as MessagesLoaded).messages.single.id, 'm1');
    response.complete({'items': []});
    await Future<void>.delayed(const Duration(milliseconds: 20));
    await bloc.close();
  });
  test('stale rooms show their cursor while refreshing', () async {
    await app.roomsDatabase!.putAll({
      'rooms': [
        {
          'id': 'room',
          'title': 'Cached',
          'type': 'group',
          'creatorId': 'p',
          'created': '2026-12-01'
        }
      ],
      'rooms_cached_at': 0,
      'rooms_next_link': '/rooms?cursor=old'
    });
    final response = Completer<Map<String, dynamic>>();
    api.rooms = () => response.future;
    final bloc = RoomsBloc(webexApis: api);
    bloc.add(const LoadRooms());
    await Future<void>.delayed(const Duration(milliseconds: 20));
    expect(bloc.state, isA<RoomsLoaded>());
    expect((bloc.state as RoomsLoaded).nextLink, '/rooms?cursor=old');
    response.completeError(StateError('offline'));
    await Future<void>.delayed(const Duration(milliseconds: 20));
    expect((bloc.state as RoomsLoaded).rooms.single.id, 'room');
    expect((bloc.state as dynamic).refreshError, isNotNull);
    await bloc.close();
  });
  test('fresh room rows survive a cache write failure', () async {
    final response = Completer<Map<String, dynamic>>();
    api.rooms = () => response.future;
    final bloc = RoomsBloc(webexApis: api);
    final ready =
        bloc.stream.firstWhere((s) => s is RoomsLoaded || s is RoomsError);
    bloc.add(const LoadRooms());
    await Future<void>.delayed(const Duration(milliseconds: 10));
    await app.roomsDatabase!.close();
    response.complete({
      'items': [
        {
          'id': 'new',
          'title': 'Fresh',
          'type': 'group',
          'creatorId': 'p',
          'created': '2026-12-01'
        }
      ]
    });
    await ready;
    expect(bloc.state, isA<RoomsLoaded>());
    expect((bloc.state as RoomsLoaded).rooms.single.id, 'new');
    await bloc.close();
  });
  test('retained old history does not skip the uncached interval', () async {
    await app.messagesDatabase!.putAll({
      'room': [message(200)],
      'room_has_more': false
    });
    api.messages = (before) async => {
          'items':
              List.generate(50, (i) => message((before == null ? 0 : 50) + i))
        };
    final bloc = MessagesBloc(webexApis: api);
    final ready =
        bloc.stream.firstWhere((s) => s is MessagesLoaded && !s.isRefreshing);
    bloc.add(const LoadMessages('room'));
    await ready;
    final more = bloc.stream.firstWhere((s) =>
        s is MessagesLoaded &&
        !s.isLoadingMore &&
        s.messages.any((m) => m.id == 'm50'));
    bloc.add(const LoadMoreMessages());
    await more.timeout(const Duration(seconds: 2));
    expect(api.requests, [null, message(49)['created']]);
    expect((bloc.state as MessagesLoaded).messages.last.id, 'm200');
    await bloc.close();
  });
  test('search scroll retains unused cached matches after remote exhaustion',
      () async {
    await app.messagesDatabase!
        .put('room', List.generate(15, (i) => message(i)));
    final bloc = MessagesBloc(webexApis: api);
    final done = bloc.stream
        .firstWhere((s) => s is MessagesSearchLoaded && !s.isSearching);
    bloc.add(const SearchMessages(roomId: 'room', query: 'match'));
    await done;
    expect((bloc.state as MessagesSearchLoaded).hasMore, isTrue);
    final more = bloc.stream.firstWhere((s) =>
        s is MessagesSearchLoaded &&
        s.messages.length == 15 &&
        !s.isLoadingMore);
    bloc.add(const LoadMoreSearchMessages());
    await more;
    expect((bloc.state as MessagesSearchLoaded).hasMore, isFalse);
    expect(api.requests, [null]);
    await bloc.close();
  });
  test('sparse search advances raw cursor across a bounded empty-match batch',
      () async {
    var page = 0;
    api.messages = (_) async {
      final start = page++ * 50;
      return {
        'items': List.generate(
            50, (i) => message(start + i, text: page == 4 ? 'match' : 'other'))
      };
    };
    final bloc = MessagesBloc(webexApis: api);
    final done = bloc.stream
        .firstWhere((s) => s is MessagesSearchLoaded && !s.isSearching);
    bloc.add(const SearchMessages(roomId: 'room', query: 'match'));
    await done;
    expect(api.requests.length, 3);
    expect((bloc.state as MessagesSearchLoaded).messages, isEmpty);
    expect((bloc.state as MessagesSearchLoaded).hasMore, isTrue);
    final more = bloc.stream.firstWhere((s) =>
        s is MessagesSearchLoaded && !s.isLoadingMore && s.messages.isNotEmpty);
    bloc.add(const LoadMoreSearchMessages());
    await more;
    expect(api.requests.last, message(149)['created']);
    expect((bloc.state as MessagesSearchLoaded).messages.length, 10);
    await bloc.close();
  });
  test(
      'refresh preserves only cached history older than the refreshed interval',
      () async {
    await app.messagesDatabase!.putAll({
      'room': [message(0), message(1), message(100)],
      'room_has_more': false
    });
    api.messages = (_) async => {
          'items': [message(0, text: 'edited'), message(2)]
        };
    final bloc = MessagesBloc(webexApis: api);
    final done =
        bloc.stream.firstWhere((s) => s is MessagesLoaded && !s.isRefreshing);
    bloc.add(const LoadMessages('room'));
    await done;
    expect((bloc.state as MessagesLoaded).messages.map((m) => m.id),
        ['m0', 'm2', 'm100']);
    expect((bloc.state as MessagesLoaded).messages.first.text, 'edited');
    await bloc.close();
  });
  test('search reconciles missing matches only inside the fetched interval',
      () async {
    await app.messagesDatabase!.put('room', [message(0), message(100)]);
    api.messages = (_) async => {
          'items': [message(1, text: 'other'), message(10, text: 'other')]
        };
    final bloc = MessagesBloc(webexApis: api);
    final done = bloc.stream
        .firstWhere((s) => s is MessagesSearchLoaded && !s.isSearching);
    bloc.add(const SearchMessages(roomId: 'room', query: 'match'));
    await done;
    expect((bloc.state as MessagesSearchLoaded).messages.map((m) => m.id),
        ['m100']);
    await bloc.close();
  });
  test('in-room search displays ten cached matches before API finishes',
      () async {
    await app.messagesDatabase!
        .put('room', List.generate(15, (i) => message(i)));
    final response = Completer<Map<String, dynamic>>();
    api.messages = (_) => response.future;
    final bloc = MessagesBloc(webexApis: api);
    bloc.add(const SearchMessages(roomId: 'room', query: 'match'));
    await Future<void>.delayed(const Duration(milliseconds: 20));
    expect(bloc.state, isA<MessagesLoaded>());
    expect((bloc.state as MessagesLoaded).messages.length, 10);
    response.complete({'items': []});
    await Future<void>.delayed(const Duration(milliseconds: 20));
    await bloc.close();
  });
}
