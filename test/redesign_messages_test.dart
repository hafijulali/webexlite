import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:ui' as ui;

import 'package:dio/dio.dart';
import 'package:flutter/material.dart';
import 'package:flutter/rendering.dart';
import 'package:flutter/services.dart';
import 'package:flutter_bloc/flutter_bloc.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:hive_ce/hive.dart';
import 'package:packer/network/apiclient.dart';
import 'package:provider/provider.dart';
import 'package:webexapis/core/apicontract.dart';
import 'package:webexapis/realtime/mercury_client.dart';
import 'package:webexapis/webexapis.dart';
import 'package:webexlite/init.dart' as app;
import 'package:webexlite/core/theme/app_theme.dart';
import 'package:webexlite/screens/messages_page/bloc/messages_bloc.dart';
import 'package:webexlite/screens/messages_page/bloc/messages_event.dart';
import 'package:webexlite/screens/messages_page/bloc/messages_state.dart';
import 'package:webexlite/screens/messages_page/messages_page.dart';

class TestMercury implements MercuryClient {
  final Stream<Map<String, dynamic>> events;
  TestMercury(this.events);
  @override
  Stream<Map<String, dynamic>> get messages => events;
  @override
  Future<void> connect(String token) async {}
  @override
  Future<void> disconnect() async {}
  @override
  Future<void> sendMessage(Map<String, dynamic> message) async {}
}

// Exercise the real API and bloc, replacing only the HTTP transport.
class MessageTransport implements HttpClientAdapter {
  final requests = <RequestOptions>[];
  Completer<ResponseBody>? sending;
  bool failSend = false;
  bool anonymous = false;
  bool failDelete = false;
  Completer<ResponseBody>? deleting;
  Completer<void>? refreshGate;
  bool deleted = false;
  String? extraText;
  Completer<ResponseBody>? accountGate;
  List<String>? incomingFiles;

  @override
  Future<ResponseBody> fetch(RequestOptions options,
      Stream<Uint8List>? requestStream, Future<void>? cancelFuture) async {
    requests.add(options);
    if (options.method == 'DELETE') {
      if (deleting != null) {
        final response = await deleting!.future;
        if (response.statusCode >= 200 && response.statusCode < 300) {
          deleted = true;
        }
        return response;
      }
      if (!failDelete) deleted = true;
      return failDelete
          ? jsonResponse({'message': 'Deletion unavailable'}, status: 503)
          : ResponseBody.fromString('', 204);
    }
    if (options.method == 'POST') {
      if (sending != null) return sending!.future;
      return jsonResponse(
          failSend ? {'message': 'Unavailable'} : {'id': 'sent'},
          status: failSend ? 503 : 200);
    }
    if (options.path == '/people/me') {
      if (accountGate != null) return accountGate!.future;
      return jsonResponse({
        'id': 'me',
        'emails': ['ME@example.com'],
        'displayName': 'My real name',
      });
    }
    if (options.path == '/people') {
      return jsonResponse({
        'items': [
          {
            'id': 'other',
            'emails': ['other@example.com'],
            'displayName': 'Other person',
          }
        ]
      });
    }
    final room = options.queryParameters['roomId'];
    final snapshot = jsonResponse({
      'items': [
        if (extraText != null)
          {
            'id': 'live',
            'roomId': room,
            'roomType': 'group',
            'personEmail': 'other@example.com',
            'text': extraText,
            'created': '2026-11-28T06:01:00Z',
          },
        {
          'id': 'incoming',
          'roomId': room,
          'roomType': 'group',
          if (!anonymous) 'personEmail': 'other@example.com',
          'text': 'Incoming in $room',
          if (incomingFiles != null) 'files': incomingFiles,
          'created': '2026-11-28T06:00:00Z',
        },
        if (!deleted)
          {
            'id': 'own',
            'roomId': room,
            'roomType': 'group',
            'personId': 'me',
            'personEmail': 'me@example.com',
            'markdown': '**Markdown message**',
            'created': '2026-11-28T05:00:00Z',
          },
      ]
    });
    await refreshGate?.future;
    return snapshot;
  }

  static ResponseBody jsonResponse(Object body, {int status = 200}) =>
      ResponseBody.fromString(jsonEncode(body), status, headers: {
        Headers.contentTypeHeader: [Headers.jsonContentType]
      });

  @override
  void close({bool force = false}) {}
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  late Directory directory;
  late MessageTransport transport;
  late WebexApis api;
  late MessagesBloc bloc;
  late Dio dio;
  late StreamController<Map<String, dynamic>> mercury;

  setUpAll(() async {
    final font = Platform.environment['WEBEXLITE_CAPTURE_FONT'];
    if (font == null) return;
    await (FontLoader('Roboto')
          ..addFont(Future.value(
              ByteData.sublistView(await File(font).readAsBytes()))))
        .load();
    final icons = File(Platform.environment['WEBEXLITE_CAPTURE_ICONS'] ??
        '${File(font).parent.path}/MaterialIcons-Regular.otf');
    if (await icons.exists()) {
      await (FontLoader('MaterialIcons')
            ..addFont(
                Future.value(ByteData.sublistView(await icons.readAsBytes()))))
          .load();
    }
  });

  setUp(() async {
    directory = await Directory.systemTemp.createTemp('webex-redesign-test-');
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(
      const MethodChannel('plugins.flutter.io/path_provider'),
      (_) async => directory.path,
    );
    transport = MessageTransport();
    mercury = StreamController<Map<String, dynamic>>.broadcast();
    dio = Dio(BaseOptions(baseUrl: 'https://fixture.invalid'))
      ..httpClientAdapter = transport;
    api = WebexApis(
      mercuryClientFactory: (_) => TestMercury(mercury.stream),
      token: Token(
        accessToken: 'synthetic-test-token',
        refreshToken: '',
        expiresIn: DateTime.now().add(const Duration(hours: 1)),
      ),
      customApiClient: DioApiClient(
          dio: dio, token: 'synthetic-test-token', tokenType: 'Bearer'),
    );
    bloc = MessagesBloc(webexApis: api);
    app.currentUserEmail = null;
    await Future<void>.delayed(const Duration(milliseconds: 20));
  });

  tearDown(() async {
    await bloc.close();
    await mercury.close();
    dio.close(force: true);
    app.currentUserEmail = null;
    await Hive.close();
    app.messagesDatabase = null;
    app.settingsDatabase = null;
    app.currentUserDatabase = null;
    await Future<void>.delayed(const Duration(milliseconds: 20));
    await directory.delete(recursive: true);
  });

  Future<void> enableCache() async {
    Hive.init(directory.path);
    app.messagesDatabase = await Hive.openBox<dynamic>('redesign-messages');
    app.settingsDatabase = await Hive.openBox<dynamic>('redesign-settings');
  }

  Future<MessagesLoaded> loadCachedRoom() async {
    final loaded = bloc.stream.firstWhere((state) => state is MessagesLoaded);
    bloc.add(const LoadMessages('room-a'));
    return await loaded.timeout(const Duration(seconds: 3)) as MessagesLoaded;
  }

  Future<void> settle(WidgetTester tester) async {
    for (var i = 0; i < 6; i++) {
      await tester.runAsync(
          () => Future<void>.delayed(const Duration(milliseconds: 15)));
      await tester.pump(const Duration(milliseconds: 100));
    }
    await tester.pumpAndSettle();
  }

  Future<void> showRoom(WidgetTester tester,
      {String room = 'room-a',
      Brightness brightness = Brightness.light,
      bool embedded = false,
      VoidCallback? onBack,
      double textScale = 1}) async {
    await tester.pumpWidget(Provider<WebexApis>.value(
      value: api,
      child: BlocProvider<MessagesBloc>.value(
        value: bloc,
        child: MaterialApp(
          builder: (context, child) => MediaQuery(
              data: MediaQuery.of(context)
                  .copyWith(textScaler: TextScaler.linear(textScale)),
              child: child!),
          theme: brightness == Brightness.dark ? AppTheme.dark : AppTheme.light,
          home: RepaintBoundary(
              key: const ValueKey('conversation-capture'),
              child: MessagesPage(
                  roomId: room,
                  roomTitle: 'Project studio',
                  roomType: 'group',
                  embedded: embedded,
                  onBack: onBack)),
        ),
      ),
    ));
    await settle(tester);
  }

  Finder getDraft() => find.byKey(const ValueKey('message-draft'));
  Finder getSend() => find.byTooltip('Send message');

  testWidgets('conversation has inline composer and no debug notification FAB',
      (tester) async {
    await showRoom(tester);
    expect(getDraft(), findsOneWidget);
    expect(getSend(), findsOneWidget);
    expect(find.byType(FloatingActionButton), findsNothing);
    expect(find.text('Project studio'), findsOneWidget);
  });

  testWidgets('incoming bubbles and composer use neutral theme surfaces',
      (tester) async {
    await showRoom(tester);
    final colors = Theme.of(tester.element(getDraft())).colorScheme;
    final bubble = tester.widget<Container>(find
        .descendant(
          of: find.byKey(const ValueKey('incoming-message-incoming')),
          matching: find.byType(Container),
        )
        .first);
    expect((bubble.decoration! as BoxDecoration).color,
        colors.surfaceContainerHigh);
    expect(tester.widget<TextField>(getDraft()).decoration!.fillColor,
        colors.surfaceContainer);
  });

  testWidgets(
      'message bubble shows one compact attachment count without fetching files',
      (tester) async {
    transport.incomingFiles = List.generate(
        5,
        (index) =>
            'https://webexapis.com/v1/contents/opaque-content-id-$index');
    await showRoom(tester);
    final bubble = find.byKey(const ValueKey('incoming-message-incoming'));
    expect(
        find.descendant(of: bubble, matching: find.byIcon(Icons.attach_file)),
        findsOneWidget);
    expect(
        find.descendant(of: bubble, matching: find.text('5')), findsOneWidget);
    expect(find.textContaining('opaque-content-id'), findsNothing);
    expect(
        transport.requests
            .where((request) => request.path.contains('/contents/')),
        isEmpty);
    expect(tester.takeException(), isNull);
    final captureDirectory =
        Platform.environment['WEBEXLITE_MESSAGE_CAPTURE_DIR'];
    if (captureDirectory != null) {
      for (final brightness in Brightness.values) {
        await showRoom(tester, brightness: brightness);
        await tester.pumpAndSettle();
        final boundary = tester.renderObject<RenderRepaintBoundary>(
            find.byKey(const ValueKey('conversation-capture')));
        await tester.runAsync(() async {
          final image = await boundary.toImage();
          final bytes = await image.toByteData(format: ui.ImageByteFormat.png);
          await File('$captureDirectory/attachments-${brightness.name}.png')
              .writeAsBytes(bytes!.buffer.asUint8List());
          image.dispose();
        });
      }
    }
  });

  testWidgets(
      'embedded header hides back while mobile back uses shell callback',
      (tester) async {
    var backed = false;
    await showRoom(tester, embedded: true);
    expect(find.byTooltip('Back to messages'), findsNothing);
    await showRoom(tester, onBack: () => backed = true);
    await tester.tap(find.byTooltip('Back to messages'));
    expect(backed, isTrue);
    expect(find.text('Project studio'), findsOneWidget);
  });

  testWidgets('missing sender identity is never classified as own',
      (tester) async {
    transport.anonymous = true;
    await showRoom(tester);
    expect(find.byKey(const ValueKey('incoming-message-incoming')),
        findsOneWidget);
    expect(find.byKey(const ValueKey('own-message-incoming')), findsNothing);
  });

  testWidgets('send disables duplicates and clears only after API success',
      (tester) async {
    await showRoom(tester);
    transport.sending = Completer<ResponseBody>();
    await tester.enterText(getDraft(), 'Hello real room');
    await tester.pumpAndSettle();
    expect(
        tester
            .widget<IconButton>(
                find.ancestor(of: getSend(), matching: find.byType(IconButton)))
            .onPressed,
        isNotNull);
    await tester.tap(getSend());
    await tester.pump();
    expect(tester.widget<TextField>(getDraft()).readOnly, isTrue);
    for (var i = 0; i < 6; i++) {
      await tester.runAsync(
          () => Future<void>.delayed(const Duration(milliseconds: 15)));
      await tester.pump(const Duration(milliseconds: 100));
    }
    await tester.tap(getSend());
    await tester.pump();
    expect(transport.requests.where((r) => r.method == 'POST'), hasLength(1));
    expect(tester.widget<TextField>(getDraft()).controller!.text,
        'Hello real room');
    expect(transport.requests.last.data,
        {'roomId': 'room-a', 'text': 'Hello real room'});
    transport.sending!.complete(MessageTransport.jsonResponse({'id': 'sent'}));
    await settle(tester);
    expect(tester.widget<TextField>(getDraft()).controller!.text, isEmpty);
    expect(
        transport.requests
            .where((r) => r.path == '/messages' && r.method == 'GET'),
        hasLength(2));
  });

  testWidgets('failed send retains draft and offers retry', (tester) async {
    await showRoom(tester);
    transport.failSend = true;
    await tester.enterText(getDraft(), 'Keep my draft');
    await tester.pump();
    await tester.tap(getSend());
    await settle(tester);
    expect(
        tester.widget<TextField>(getDraft()).controller!.text, 'Keep my draft');
    expect(find.text('Message not sent. Your draft is saved.'), findsOneWidget);
    transport.failSend = false;
    await tester.tap(find.text('Retry'));
    await settle(tester);
    expect(tester.widget<TextField>(getDraft()).controller!.text, isEmpty);
  });

  testWidgets('pending delete keeps message and rejects duplicate requests',
      (tester) async {
    await showRoom(tester);
    transport.deleting = Completer<ResponseBody>();
    bloc.add(const DeleteMessage('own'));
    bloc.add(const DeleteMessage('own'));
    await settle(tester);
    expect(find.text('**Markdown message**'), findsOneWidget);
    expect(transport.requests.where((r) => r.method == 'DELETE'), hasLength(1));
    transport.deleting!.complete(ResponseBody.fromString('', 204));
    await settle(tester);
    expect(find.text('**Markdown message**'), findsNothing);
    expect(find.text('Incoming in room-a'), findsOneWidget);
  });

  testWidgets(
      'HTTP delete failure retains message and shows retry without replacing thread',
      (tester) async {
    await showRoom(tester);
    transport.failDelete = true;
    bloc.add(const DeleteMessage('own'));
    await settle(tester);
    expect(find.text('**Markdown message**'), findsOneWidget);
    expect(find.text('Incoming in room-a'), findsOneWidget);
    expect(
        find.text('Message could not be deleted. Try again.'), findsOneWidget);
    transport.failDelete = false;
    await tester.tap(find.text('Retry delete'));
    await settle(tester);
    expect(find.text('**Markdown message**'), findsNothing);
    expect(find.text('Message could not be deleted. Try again.'), findsNothing);
  });

  testWidgets('old delete completion cannot replace a newly selected room',
      (tester) async {
    await showRoom(tester);
    transport.deleting = Completer<ResponseBody>();
    bloc.add(const DeleteMessage('own'));
    await settle(tester);
    await showRoom(tester, room: 'room-b');
    transport.deleting!.complete(ResponseBody.fromString('', 204));
    await settle(tester);
    expect(find.text('Incoming in room-b'), findsOneWidget);
    expect(find.text('**Markdown message**'), findsOneWidget);
    expect(find.text('Message could not be deleted. Try again.'), findsNothing);
  });

  test('confirmed delete cannot resurrect from Hive after reopening room',
      () async {
    await enableCache();
    await loadCachedRoom();
    await app.messagesDatabase!.put('other-room', [
      {'id': 'unrelated'}
    ]);
    final deleted = bloc.stream.firstWhere((state) =>
        state is MessagesLoaded && !state.messages.any((m) => m.id == 'own'));
    bloc.add(const DeleteMessage('own'));
    await deleted.timeout(const Duration(seconds: 3));
    await bloc.close();
    bloc = MessagesBloc(webexApis: api);
    final reopened = await loadCachedRoom();
    expect(reopened.messages.any((m) => m.id == 'own'), isFalse);
    expect(reopened.messages.any((m) => m.id == 'incoming'), isTrue);
    expect(app.messagesDatabase!.get('other-room'), [
      {'id': 'unrelated'}
    ]);
  });

  test('failed delete leaves Hive snapshot intact', () async {
    await enableCache();
    await loadCachedRoom();
    final before = jsonEncode(app.messagesDatabase!.get('room-a'));
    final cachedAt = app.messagesDatabase!.get('room-a_cached_at');
    transport.failDelete = true;
    final failed = bloc.stream.firstWhere(
        (state) => state is MessagesLoaded && state.deleteError != null);
    bloc.add(const DeleteMessage('own'));
    final loaded =
        await failed.timeout(const Duration(seconds: 3)) as MessagesLoaded;
    expect(jsonEncode(app.messagesDatabase!.get('room-a')), before);
    expect(app.messagesDatabase!.get('room-a_cached_at'), cachedAt);
    expect(loaded.messages.any((m) => m.id == 'own'), isTrue);
  });

  test('overlapping refresh cannot restore confirmed deletion in state or Hive',
      () async {
    await enableCache();
    await loadCachedRoom();
    transport.deleting = Completer<ResponseBody>();
    final pending = bloc.stream.firstWhere((state) =>
        state is MessagesLoaded && state.deletingMessageIds.contains('own'));
    bloc.add(const DeleteMessage('own'));
    await pending;
    transport.refreshGate = Completer<void>();
    bloc.add(const LoadMessages('room-a', forceRefresh: true));
    for (var i = 0;
        i < 50 &&
            transport.requests
                    .where((r) => r.path == '/messages' && r.method == 'GET')
                    .length <
                2;
        i++) {
      await Future<void>.delayed(const Duration(milliseconds: 10));
    }
    final refreshed =
        bloc.stream.firstWhere((state) => state is MessagesLoaded);
    transport.deleting!.complete(ResponseBody.fromString('', 204));
    await Future<void>.delayed(const Duration(milliseconds: 40));
    transport.refreshGate!.complete();
    final loaded =
        await refreshed.timeout(const Duration(seconds: 3)) as MessagesLoaded;
    expect(loaded.messages.any((m) => m.id == 'own'), isFalse);
    final cached = app.messagesDatabase!.get('room-a') as List?;
    expect(cached?.any((item) => item['id'] == 'own') ?? false, isFalse);
    await bloc.close();
    bloc = MessagesBloc(webexApis: api);
    expect(
        (await loadCachedRoom()).messages.any((m) => m.id == 'own'), isFalse);
  });

  testWidgets('ownership uses real account and never null equals null',
      (tester) async {
    await showRoom(tester);
    expect(find.byKey(const ValueKey('own-message-own')), findsOneWidget);
    expect(find.byKey(const ValueKey('incoming-message-incoming')),
        findsOneWidget);
    expect(find.text('Other person'), findsOneWidget);
    expect(find.text('My real name'), findsOneWidget);
    expect(find.text('**Markdown message**'), findsOneWidget);
  });

  testWidgets('unverified prior-account Hive identity cannot grant ownership',
      (tester) async {
    await tester.runAsync(() async {
      await enableCache();
      app.currentUserDatabase = await Hive.openBox<dynamic>('redesign-account');
      await app.currentUserDatabase!.put('me', {
        'id': 'other',
        'emails': ['other@example.com'],
        'displayName': 'Prior account'
      });
    });
    await showRoom(tester);
    expect(find.byKey(const ValueKey('incoming-message-incoming')),
        findsOneWidget);
    expect(find.byKey(const ValueKey('own-message-own')), findsOneWidget);
    expect(find.text('Prior account'), findsNothing);
  });

  testWidgets('late account lookup after identity reset cannot grant ownership',
      (tester) async {
    transport.accountGate = Completer<ResponseBody>();
    await showRoom(tester);
    app.currentAccountGeneration++;
    transport.accountGate!.complete(MessageTransport.jsonResponse({
      'id': 'me',
      'emails': ['me@example.com'],
      'displayName': 'Expired account',
    }));
    await settle(tester);
    expect(find.byKey(const ValueKey('own-message-own')), findsNothing);
    expect(find.byKey(const ValueKey('incoming-message-own')), findsOneWidget);
    expect(find.text('Expired account'), findsNothing);
  });

  testWidgets(
      'Mercury reapplies submitted search without submitting draft edits',
      (tester) async {
    await showRoom(tester);
    await tester.tap(find.byTooltip('Search conversation'));
    await tester.pumpAndSettle();
    final search = find.byWidgetPredicate((widget) =>
        widget is TextField &&
        widget.decoration?.hintText == 'Search this conversation');
    await tester.enterText(search, 'Incoming');
    await tester.testTextInput.receiveAction(TextInputAction.search);
    await settle(tester);
    expect(find.text('**Markdown message**'), findsNothing);
    await tester.enterText(search, 'Unsubmitted draft');
    transport.extraText = 'Incoming live update';
    mercury.add({
      'data': {
        'eventType': 'conversation.activity',
        'activity': {
          'verb': 'post',
          'target': {'id': 'room-a'}
        }
      }
    });
    await settle(tester);
    expect(find.text('Incoming live update'), findsOneWidget);
    expect(find.text('Incoming in room-a'), findsOneWidget);
    expect(find.text('**Markdown message**'), findsNothing);
    expect(
        tester.widget<TextField>(search).controller!.text, 'Unsubmitted draft');
  });

  for (final failure in [false, true]) {
    test(
        'held delete ${failure ? 'failure' : 'success'} reconciles latest same-room refresh',
        () async {
      await enableCache();
      await loadCachedRoom();
      transport.deleting = Completer<ResponseBody>();
      final pending = bloc.stream.firstWhere((state) =>
          state is MessagesLoaded && state.deletingMessageIds.contains('own'));
      bloc.add(const DeleteMessage('own'));
      await pending;
      final refresh =
          bloc.stream.firstWhere((state) => state is MessagesLoaded);
      bloc.add(const LoadMessages('room-a', forceRefresh: true));
      final refreshed =
          await refresh.timeout(const Duration(seconds: 3)) as MessagesLoaded;
      expect(refreshed.deletingMessageIds, contains('own'));
      final completed = bloc.stream.firstWhere((state) =>
          state is MessagesLoaded &&
          (failure
              ? state.deleteError != null
              : !state.messages.any((message) => message.id == 'own')));
      transport.deleting!.complete(failure
          ? MessageTransport.jsonResponse({'message': 'Unavailable'},
              status: 503)
          : ResponseBody.fromString('', 204));
      final loaded =
          await completed.timeout(const Duration(seconds: 3)) as MessagesLoaded;
      expect(loaded.messages.any((message) => message.id == 'own'), failure);
      expect(
          loaded.messages.any((message) => message.id == 'incoming'), isTrue);
      expect(loaded.deletingMessageIds, isEmpty);
      expect(loaded.deleteError, failure ? isNotNull : isNull);
    });
  }

  testWidgets('room changes reset drafts and load the selected room',
      (tester) async {
    await showRoom(tester);
    await tester.enterText(getDraft(), 'Draft only for A');
    await showRoom(tester, room: 'room-b');
    expect(find.text('Incoming in room-a'), findsNothing);
    expect(find.text('Incoming in room-b'), findsOneWidget);
    expect(tester.widget<TextField>(getDraft()).controller!.text, isEmpty);
  });

  testWidgets('Enter sends while Shift Enter and IME composition do not',
      (tester) async {
    await showRoom(tester);
    await tester.enterText(getDraft(), 'Composing');
    tester.testTextInput.updateEditingValue(const TextEditingValue(
      text: 'Composing',
      selection: TextSelection.collapsed(offset: 9),
      composing: TextRange(start: 0, end: 9),
    ));
    await tester.sendKeyEvent(LogicalKeyboardKey.enter);
    await tester.pump();
    expect(transport.requests.where((r) => r.method == 'POST'), isEmpty);
    await tester.enterText(getDraft(), 'Keyboard message');
    await tester.sendKeyDownEvent(LogicalKeyboardKey.shiftLeft);
    await tester.sendKeyEvent(LogicalKeyboardKey.enter);
    await tester.sendKeyUpEvent(LogicalKeyboardKey.shiftLeft);
    expect(transport.requests.where((r) => r.method == 'POST'), isEmpty);
    await tester.sendKeyEvent(LogicalKeyboardKey.enter);
    await settle(tester);
    expect(transport.requests.where((r) => r.method == 'POST'), hasLength(1));
  });

  for (final brightness in Brightness.values) {
    testWidgets('narrow scaled conversation remains usable in $brightness',
        (tester) async {
      await tester.binding.setSurfaceSize(const Size(320, 740));
      addTearDown(() => tester.binding.setSurfaceSize(null));
      await showRoom(tester, brightness: brightness, textScale: 2);
      expect(getDraft(), findsOneWidget);
      expect(tester.takeException(), isNull);
    });
  }
}
