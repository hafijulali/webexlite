import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:dio/dio.dart';
import 'package:webexlite/core/theme/material_compat.dart';
import 'package:flutter/services.dart';
import 'package:flutter_bloc/flutter_bloc.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:hive_ce/hive.dart';
import 'package:packer/network/apiclient.dart';
import 'package:provider/provider.dart';
import 'package:webexapis/core/apicontract.dart';
import 'package:webexapis/realtime/mercury_client.dart';
import 'package:webexapis/webexapis.dart';
import 'package:webexlite/core/services/message_history_pages.dart';
import 'package:webexlite/init.dart' as app;
import 'package:webexlite/screens/messages_page/bloc/messages_bloc.dart';
import 'package:webexlite/screens/messages_page/bloc/messages_event.dart';
import 'package:webexlite/screens/messages_page/bloc/messages_state.dart';
import 'package:webexlite/screens/messages_page/messages_page.dart';

class ControlledMercury implements MercuryClient {
  int listeners = 0;
  int cancellations = 0;
  late final events = StreamController<Map<String, dynamic>>.broadcast(
    onListen: () => listeners++,
    onCancel: () => cancellations++,
  );

  @override
  Stream<Map<String, dynamic>> get messages => events.stream;

  @override
  Future<void> connect(String accessToken) async {}

  @override
  Future<void> disconnect() async {}

  @override
  Future<void> sendMessage(Map<String, dynamic> message) async {}
}

class _HeldMessagesApi extends Fake implements WebexApis {
  final responses = <Completer<Map<String, dynamic>>>[];
  final rooms = <String>[];
  int active = 0;
  int peak = 0;

  @override
  Future<Map<String, dynamic>> getMessages(
      {int max = 10, String roomId = '', String? before, String? after}) async {
    active++;
    if (active > peak) peak = active;
    final response = Completer<Map<String, dynamic>>();
    responses.add(response);
    rooms.add(roomId);
    try {
      return await response.future;
    } finally {
      active--;
    }
  }
}

class _NavigatingMessagesBloc extends MessagesBloc {
  _NavigatingMessagesBloc({required super.webexApis, required this.navigate});
  final MessagesEvent navigate;

  @override
  void onTransition(Transition<MessagesEvent, MessagesState> transition) {
    super.onTransition(transition);
    if (transition.nextState is MessagesError) add(navigate);
  }
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  late Directory directory;
  late HttpServer server;
  late WebexApis api;
  late ControlledMercury mercury;
  late Dio dio;
  HttpOverrides? previousHttpOverrides;
  Completer<void>? holdSecondResponse;
  Completer<void>? secondResponseFinished;
  late String Function(int) responseText;
  final requests = <Uri>[];
  final roomId = base64Encode(utf8.encode('ciscospark://us/ROOM/room-123'));

  Map<String, dynamic> activity(String target) => {
        'data': {
          'eventType': 'conversation.activity',
          'activity': {
            'verb': 'post',
            'target': {'id': target},
            'object': {'content': 'ciphertext-must-not-be-rendered'},
          },
        },
      };

  setUp(() async {
    // Use real loopback REST and actual Hive caching, not a fake MessagesBloc.
    previousHttpOverrides = HttpOverrides.current;
    HttpOverrides.global = null;
    directory = await Directory.systemTemp.createTemp('webex-message-widget-');
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(
      const MethodChannel('plugins.flutter.io/path_provider'),
      // Packer's private logger may initialize after the Hive fixture ends.
      (call) async => call.method == 'getApplicationSupportDirectory'
          ? Directory.systemTemp.path
          : directory.path,
    );
    Hive.init(directory.path);
    app.settingsDatabase = await Hive.openBox<dynamic>('widget-settings');
    app.messagesDatabase = await Hive.openBox<dynamic>('widget-messages');
    app.peopleDatabase = await Hive.openBox<dynamic>('widget-people');
    requests.clear();
    holdSecondResponse = null;
    secondResponseFinished = null;
    responseText = (sequence) =>
        sequence == 1 ? 'Initial REST message' : 'Fresh REST message';
    server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    server.listen((request) async {
      // Account verification is independent of the ordered message snapshots.
      final isMessageRequest = request.uri.path == '/messages';
      if (isMessageRequest) requests.add(request.uri);
      final sequence = requests.length;
      request.response.headers.contentType = ContentType.json;
      if (request.uri.path == '/people/me') {
        request.response.write(jsonEncode({
          'id': 'widget-account',
          'emails': ['widget-account@example.com'],
          'displayName': 'Widget account',
        }));
      } else if (!isMessageRequest) {
        request.response.statusCode = HttpStatus.notFound;
        request.response.write(jsonEncode({'message': 'Unexpected endpoint'}));
      } else {
        if (sequence == 2) await holdSecondResponse?.future;
        request.response.write(jsonEncode({
          'items': [
            {
              'id': 'message-$sequence',
              'roomId': roomId,
              'roomType': 'group',
              'text': responseText(sequence),
              'created': '2026-11-28T06:00:00Z',
            }
          ],
        }));
      }
      await request.response.close();
      if (isMessageRequest && sequence == 2) {
        secondResponseFinished?.complete();
      }
    });
    mercury = ControlledMercury();
    dio = Dio(BaseOptions(baseUrl: 'http://127.0.0.1:${server.port}'));
    api = WebexApis(
      token: Token(
        accessToken: 'synthetic-widget-token',
        refreshToken: '',
        expiresIn: DateTime.now().add(const Duration(hours: 1)),
      ),
      customApiClient: DioApiClient(
        dio: dio,
        token: 'synthetic-widget-token',
        tokenType: 'Bearer',
      ),
      mercuryClientFactory: (_) => mercury,
    );
  });

  tearDown(() async {
    if (holdSecondResponse != null && !holdSecondResponse!.isCompleted) {
      holdSecondResponse!.complete();
    }
    dio.close(force: true);
    await mercury.events.close();
    await server.close(force: true);
    await Hive.close();
    app.settingsDatabase = null;
    app.messagesDatabase = null;
    app.peopleDatabase = null;
    HttpOverrides.global = previousHttpOverrides;
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(
            const MethodChannel('plugins.flutter.io/path_provider'), null);
    await directory.delete(recursive: true);
  });

  test('forced message refresh burst has one request and one trailing refresh',
      () async {
    final controlled = _HeldMessagesApi();
    final bloc = MessagesBloc(webexApis: controlled);
    try {
      bloc.add(LoadMessages(roomId));
      await Future<void>.delayed(Duration.zero);
      expect(controlled.responses, hasLength(1));
      // These are the forced events emitted by the page's Mercury listener.
      for (var i = 0; i < 20; i++) {
        bloc.add(LoadMessages(roomId, forceRefresh: true));
      }
      await Future<void>.delayed(Duration.zero);
      expect(controlled.responses, hasLength(1));
      expect(controlled.peak, 1);
      final firstLoaded = bloc.stream.firstWhere(
          (state) => state is MessagesLoaded && !state.isRefreshing);
      controlled.responses.first.complete({'items': []});
      await firstLoaded;
      await Future<void>.delayed(Duration.zero);
      expect(controlled.responses, hasLength(2));
      controlled.responses.last.complete({
        'items': [
          {
            'id': 'latest',
            'roomId': roomId,
            'roomType': 'group',
            'text': 'Latest after burst',
            'created': '2026-11-28T06:00:00Z',
          }
        ]
      });
      await bloc.stream.firstWhere((state) =>
          state is MessagesLoaded &&
          !state.isRefreshing &&
          state.messages.any((m) => m.id == 'latest'));
      expect(controlled.responses, hasLength(2));
      expect(controlled.peak, 1);
      expect(
          (await MessageHistoryPages(app.messagesHistory)
                  .readPage(MessageHistoryPages.headKey(roomId)))!
              .rows
              .single['id'],
          'latest');
    } finally {
      for (final response in controlled.responses) {
        if (!response.isCompleted) response.complete({'items': []});
      }
      await bloc.close();
    }
  });

  test('failed refresh retains cache and still drains its dirty refresh',
      () async {
    await app.messagesDatabase!.put(roomId, [
      {
        'id': 'cached',
        'roomId': roomId,
        'roomType': 'group',
        'text': 'Cached message',
      }
    ]);
    final controlled = _HeldMessagesApi();
    final bloc = MessagesBloc(webexApis: controlled);
    try {
      bloc.add(LoadMessages(roomId));
      await Future<void>.delayed(Duration.zero);
      bloc.add(LoadMessages(roomId, forceRefresh: true));
      await Future<void>.delayed(Duration.zero);
      final failed =
          bloc.stream.firstWhere((s) => s is MessagesLoaded && !s.isRefreshing);
      controlled.responses.first.completeError(StateError('offline'));
      await failed;
      await Future<void>.delayed(Duration.zero);
      expect(controlled.responses, hasLength(2));
      expect((bloc.state as MessagesLoaded).messages.single.id, 'cached');
      expect(controlled.peak, 1);
    } finally {
      for (final response in controlled.responses) {
        if (!response.isCompleted) response.complete({'items': []});
      }
      await bloc.close();
    }
  });

  for (final action in ['search', 'room', 'account', 'close']) {
    test('$action supersession discards the old room dirty refresh', () async {
      final generation = app.currentAccountGeneration;
      final controlled = _HeldMessagesApi();
      final bloc = MessagesBloc(webexApis: controlled);
      Future<void>? closing;
      try {
        bloc.add(LoadMessages(roomId));
        await Future<void>.delayed(Duration.zero);
        bloc.add(LoadMessages(roomId, forceRefresh: true));
        await Future<void>.delayed(Duration.zero);
        switch (action) {
          case 'search':
            bloc.add(SearchMessages(roomId: roomId, query: 'needle'));
          case 'room':
            bloc.add(const LoadMessages('other-room'));
          case 'account':
            ++app.currentAccountGeneration;
          case 'close':
            closing = bloc.close();
        }
        await Future<void>.delayed(Duration.zero);
        expect(controlled.responses,
            hasLength(action == 'search' || action == 'room' ? 2 : 1));
        controlled.responses.first.complete({'items': []});
        await Future<void>.delayed(Duration.zero);
        await Future<void>.delayed(Duration.zero);
        expect(controlled.responses,
            hasLength(action == 'search' || action == 'room' ? 2 : 1),
            reason: 'An obsolete load must not schedule its dirty follow-up.');
        if (action == 'room') {
          // The old finalizer must not erase the newer room's active token.
          bloc.add(const LoadMessages('other-room', forceRefresh: true));
          await Future<void>.delayed(Duration.zero);
          expect(controlled.rooms, [roomId, 'other-room']);
        }
        expect(app.messagesDatabase!.get(MessageHistoryPages.headKey(roomId)),
            isNull);
      } finally {
        for (final response in controlled.responses) {
          if (!response.isCompleted) response.complete({'items': []});
        }
        await (closing ?? bloc.close());
        app.currentAccountGeneration = generation;
      }
    });
  }

  for (final search in [false, true]) {
    test(
        'queued ${search ? 'search' : 'room'} beats a failed load trailing refresh',
        () async {
      final controlled = _HeldMessagesApi();
      final bloc = _NavigatingMessagesBloc(
          webexApis: controlled,
          navigate: search
              ? SearchMessages(roomId: roomId, query: 'needle')
              : const LoadMessages('other-room'));
      try {
        bloc.add(LoadMessages(roomId));
        await Future<void>.delayed(Duration.zero);
        bloc.add(LoadMessages(roomId, forceRefresh: true));
        await Future<void>.delayed(Duration.zero);
        controlled.responses.first.completeError(StateError('offline'));
        await Future<void>.delayed(Duration.zero);
        await Future<void>.delayed(Duration.zero);
        expect(controlled.rooms, [roomId, search ? roomId : 'other-room'],
            reason:
                'An enqueued trailing refresh must recheck its generation.');
      } finally {
        for (final response in controlled.responses) {
          if (!response.isCompleted) response.complete({'items': []});
        }
        await bloc.close();
      }
    });
  }

  testWidgets('Mercury invalidates only its room and stops after page disposal',
      (tester) async {
    await tester.runAsync(() async {
      final bloc = MessagesBloc(webexApis: api);
      try {
        Future<void> pumpUntil(bool Function() condition) async {
          for (var i = 0; i < 100; i++) {
            await Future<void>.delayed(const Duration(milliseconds: 10));
            await tester.pump();
            if (condition()) return;
          }
          fail('Actual widget/REST state did not reach the expected condition: '
              'state=${bloc.state}; requests=$requests; '
              'texts=${tester.widgetList<Text>(find.byType(Text)).map((t) => t.data).toList()}');
        }

        await tester.pumpWidget(Provider<WebexApis?>.value(
          value: api,
          child: BlocProvider<MessagesBloc>.value(
            value: bloc,
            child: MaterialApp(
              home: MessagesPage(
                roomId: roomId,
                roomTitle: 'Test room',
                roomType: 'group',
              ),
            ),
          ),
        ));
        await pumpUntil(
            () => find.text('Initial REST message').evaluate().isNotEmpty);
        expect(requests, hasLength(1));
        expect(requests.single.path, '/messages');
        expect(requests.single.queryParameters['roomId'], roomId);
        expect(mercury.listeners, 1);
        // Cache is populated, so a refresh without forceRefresh would be ineffective.
        expect(
            app.messagesDatabase!
                .containsKey(MessageHistoryPages.headKey(roomId)),
            isTrue);

        mercury.events.add(activity('another-room'));
        await tester.pump();
        await Future<void>.delayed(const Duration(milliseconds: 80));
        await tester.pump();
        expect(requests, hasLength(1));
        expect(find.text('Initial REST message'), findsOneWidget);

        mercury.events.add(activity('room-123'));
        await pumpUntil(
            () => find.text('Fresh REST message').evaluate().isNotEmpty);
        expect(requests, hasLength(2));
        expect(requests.last.queryParameters['roomId'], roomId);
        expect(find.text('Initial REST message'), findsNothing);
        expect(find.text('ciphertext-must-not-be-rendered'), findsNothing);

        await tester.pumpWidget(const SizedBox.shrink());
        await tester.pump();
        expect(mercury.cancellations, 1);
        mercury.events.add(activity('room-123'));
        await tester.pump();
        await Future<void>.delayed(const Duration(milliseconds: 80));
        await tester.pump();
        expect(requests, hasLength(2));
        expect(tester.takeException(), isNull);
      } finally {
        await tester.pumpWidget(const SizedBox.shrink());
        await bloc.close();
      }
    });
  });

  testWidgets(
      'queued Mercury refresh fetches the newest snapshot after a burst',
      (tester) async {
    await tester.runAsync(() async {
      holdSecondResponse = Completer<void>();
      secondResponseFinished = Completer<void>();
      responseText = (sequence) => sequence == 1
          ? 'Initial REST message'
          : sequence == 2
              ? 'Delayed older REST message'
              : 'Newest REST message';
      final bloc = MessagesBloc(webexApis: api);
      try {
        Future<void> pumpUntil(bool Function() condition) async {
          for (var i = 0; i < 100; i++) {
            await Future<void>.delayed(const Duration(milliseconds: 10));
            await tester.pump();
            if (condition()) return;
          }
          fail('Ordered HTTP fixture did not reach expected state: '
              'requests=$requests; state=${bloc.state}');
        }

        await tester.pumpWidget(Provider<WebexApis?>.value(
          value: api,
          child: BlocProvider<MessagesBloc>.value(
            value: bloc,
            child: MaterialApp(
              home: MessagesPage(
                roomId: roomId,
                roomTitle: 'Test room',
                roomType: 'group',
              ),
            ),
          ),
        ));
        await pumpUntil(
            () => find.text('Initial REST message').evaluate().isNotEmpty);
        mercury.events.add(activity('room-123'));
        await pumpUntil(() => requests.length == 2);
        // A second event arrives while the older snapshot is still in flight.
        mercury.events.add(activity('room-123'));
        await tester.pump();
        expect(requests, hasLength(2),
            reason: 'The same-room signal must not overlap the held request.');
        holdSecondResponse!.complete();
        await secondResponseFinished!.future;
        await pumpUntil(
            () => find.text('Newest REST message').evaluate().isNotEmpty);
        expect(requests, hasLength(3));
        for (var i = 0; i < 10; i++) {
          await Future<void>.delayed(const Duration(milliseconds: 10));
          await tester.pump();
        }
        expect(find.text('Newest REST message'), findsOneWidget);
        expect(find.text('Delayed older REST message'), findsNothing);
        expect(
            (await MessageHistoryPages(app.messagesHistory)
                    .readPage(MessageHistoryPages.headKey(roomId)))!
                .rows
                .single['text'],
            'Newest REST message');
        expect(tester.takeException(), isNull);
      } finally {
        if (!holdSecondResponse!.isCompleted) holdSecondResponse!.complete();
        await tester.pumpWidget(const SizedBox.shrink());
        await bloc.close();
      }
    });
  });
}
