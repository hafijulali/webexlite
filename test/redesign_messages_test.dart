import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:ui' as ui;

import 'package:dio/dio.dart';
import 'package:flutter/material.dart';
import 'package:flutter/gestures.dart';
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

bool _hasBoldSpan(InlineSpan span) =>
    (span.style?.fontWeight?.index ?? 0) >= FontWeight.w700.index ||
    (span is TextSpan && (span.children?.any(_hasBoldSpan) ?? false));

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
  bool failAccount = false;
  String accountId = 'me';
  String? ownText;
  String? ownMarkdown = '**Markdown message**';
  String? ownHtml;
  bool withMarkdownReply = false;
  bool emptyRoom = false;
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
      if (failAccount) {
        return jsonResponse({'message': 'Unavailable'}, status: 503);
      }
      return jsonResponse({
        'id': accountId,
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
    if (emptyRoom) return jsonResponse({'items': <Object>[]});
    final reply = {
      'id': 'reply',
      'parentId': 'own',
      'roomId': room,
      'roomType': 'group',
      'personEmail': 'other@example.com',
      'markdown': '**Markdown reply**',
      'created': '2026-11-28T05:01:00Z',
    };
    if (withMarkdownReply && options.queryParameters['parentId'] == 'own') {
      return jsonResponse({
        'items': [reply]
      });
    }
    final snapshot = jsonResponse({
      'items': [
        if (withMarkdownReply) reply,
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
            if (ownText != null) 'text': ownText,
            if (ownMarkdown != null) 'markdown': ownMarkdown,
            if (ownHtml != null) 'html': ownHtml,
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
    final codeFont = Platform.environment['WEBEXLITE_CAPTURE_CODE_FONT'];
    if (codeFont != null) {
      await (FontLoader('monospace')
            ..addFont(Future.value(
                ByteData.sublistView(await File(codeFont).readAsBytes()))))
          .load();
    }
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
      // Packer's private logger may initialize after the Hive fixture ends.
      (call) async => call.method == 'getApplicationSupportDirectory'
          ? Directory.systemTemp.path
          : directory.path,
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
    if (transport.accountGate?.isCompleted == false) return;
    await tester.pumpAndSettle();
  }

  Future<void> drainDatabases(WidgetTester tester) async {
    for (final entry in {
      'settings': app.settingsDatabase,
      'messages': app.messagesDatabase,
    }.entries) {
      final database = entry.value;
      if (database == null || !database.isOpen) continue;
      var flushed = false;
      Object? flushError;
      database.flush().then((_) {
        flushed = true;
      }, onError: (Object error) {
        flushError = error;
        flushed = true;
      });
      // Hive serializes writes with Futures in the originating fake test zone.
      // Pump those continuations while allowing real filesystem I/O to run.
      for (var i = 0; i < 50 && !flushed; i++) {
        await tester.runAsync(
            () => Future<void>.delayed(const Duration(milliseconds: 10)));
        await tester.pump();
      }
      expect(flushed, isTrue,
          reason: 'Pending Hive ${entry.key} writes must finish');
      expect(flushError, isNull);
    }
  }

  Future<void> withDatabases(
      WidgetTester tester, Future<void> Function() body) async {
    await tester.runAsync(enableCache);
    try {
      await body();
    } finally {
      await tester.pumpWidget(const SizedBox.shrink());
      await tester.pumpAndSettle();
      var closed = false;
      Object? closeError;
      Hive.close().then((_) {
        closed = true;
      }, onError: (Object error) {
        closeError = error;
        closed = true;
      });
      // Hive's notifier close also schedules work in the widget test zone.
      // Complete it while that zone is still pumping, before normal teardown.
      for (var i = 0; i < 100 && !closed; i++) {
        await tester.runAsync(
            () => Future<void>.delayed(const Duration(milliseconds: 10)));
        await tester.pump();
      }
      expect(closed, isTrue,
          reason: 'Widget Hive fixture must close completely');
      expect(closeError, isNull);
    }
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
    await drainDatabases(tester);
  }

  Finder getDraft() => find.byKey(const ValueKey('message-draft'));
  Finder getSend() => find.byTooltip('Send message');

  Finder renderedMarkdown() => find.byWidgetPredicate((widget) =>
      widget is RichText &&
      widget.text.toPlainText() == 'Markdown message' &&
      _hasBoldSpan(widget.text));

  Finder markdownSetting() => find.ancestor(
      of: find.textContaining(RegExp(r'^(Enable|Disable) Markdown$')),
      matching: find.byType(PopupMenuItem<String>));

  Future<void> toggleMarkdown(WidgetTester tester) async {
    await tester.tap(find.byTooltip('Conversation options'));
    await settle(tester);
    await tester.tap(markdownSetting());
    await settle(tester);
    await drainDatabases(tester);
  }

  testWidgets('Markdown renders as bold rich text by default', (tester) async {
    await showRoom(tester);
    expect(renderedMarkdown(), findsOneWidget);
    expect(find.text('**Markdown message**'), findsNothing);
    expect(find.text('Incoming in room-a'), findsOneWidget);
  });

  testWidgets('expanded Markdown replies follow the chat rendering toggle',
      (tester) async {
    transport.withMarkdownReply = true;
    await showRoom(tester);
    await tester.tap(find.text('View replies'));
    await settle(tester);
    final renderedReply = find.byWidgetPredicate((widget) =>
        widget is RichText &&
        widget.text.toPlainText() == 'Markdown reply' &&
        _hasBoldSpan(widget.text));
    expect(renderedReply, findsOneWidget);
    expect(renderedMarkdown(), findsOneWidget);
    await toggleMarkdown(tester);
    expect(find.text('**Markdown reply**'), findsOneWidget);
    expect(find.text('**Markdown message**'), findsOneWidget);
    expect(renderedReply, findsNothing);
    expect(find.text('Hide replies'), findsOneWidget);
    await toggleMarkdown(tester);
    expect(renderedReply, findsOneWidget);
  });

  testWidgets('mixed Markdown conversation remains usable in both themes',
      (tester) async {
    transport.ownMarkdown = '# Release notes\n\n**Ready to review**\n\n'
        '- One focused change\n- Another change\n\n'
        '> Keep the conversation readable\n\n'
        '```dart\nfinal ready = true;\n```';
    await tester.binding.setSurfaceSize(const Size(390, 844));
    addTearDown(() => tester.binding.setSurfaceSize(null));
    for (final brightness in Brightness.values) {
      await showRoom(tester, brightness: brightness);
      expect(find.text('Release notes', findRichText: true), findsOneWidget);
      expect(find.text('Ready to review', findRichText: true), findsOneWidget);
      expect(
          find.text('One focused change', findRichText: true), findsOneWidget);
      expect(
          find.text('final ready = true;', findRichText: true), findsOneWidget);
      expect(getDraft(), findsOneWidget);
      expect(tester.takeException(), isNull);
      final captureDirectory =
          Platform.environment['WEBEXLITE_MESSAGE_CAPTURE_DIR'];
      if (captureDirectory != null) {
        final boundary = tester.renderObject<RenderRepaintBoundary>(
            find.byKey(const ValueKey('conversation-capture')));
        await tester.runAsync(() async {
          final image = await boundary.toImage();
          final bytes = await image.toByteData(format: ui.ImageByteFormat.png);
          await File('$captureDirectory/markdown-${brightness.name}.png')
              .writeAsBytes(bytes!.buffer.asUint8List());
          image.dispose();
        });
      }
    }
  });

  testWidgets('empty text does not suppress a real Markdown message',
      (tester) async {
    transport.ownText = '   ';
    await showRoom(tester);
    expect(renderedMarkdown(), findsOneWidget);
    await toggleMarkdown(tester);
    expect(find.text('**Markdown message**'), findsOneWidget);
  });

  testWidgets('HTML-only body has a readable Copy fallback', (tester) async {
    transport.ownMarkdown = null;
    transport.ownHtml = '<p><strong>HTML &amp; readable</strong></p>';
    String? copied;
    tester.binding.defaultBinaryMessenger
        .setMockMethodCallHandler(SystemChannels.platform, (call) async {
      if (call.method == 'Clipboard.setData') {
        copied = (call.arguments as Map)['text'] as String?;
      }
      return null;
    });
    addTearDown(() => tester.binding.defaultBinaryMessenger
        .setMockMethodCallHandler(SystemChannels.platform, null));
    await showRoom(tester);
    final rendered = find.byWidgetPredicate((widget) =>
        widget is RichText &&
        widget.text.toPlainText() == 'HTML & readable' &&
        _hasBoldSpan(widget.text));
    expect(rendered, findsOneWidget);
    await tester.longPress(rendered);
    await tester.pumpAndSettle();
    await tester.tap(find.text('Copy'));
    await settle(tester);
    expect(copied?.trim(), 'HTML & readable');
  });

  testWidgets(
      'conversation menu shows icon actions and toggles Markdown off and on',
      (tester) async {
    await showRoom(tester);
    await tester.tap(find.byTooltip('Conversation options'));
    await tester.pumpAndSettle();
    final setting = markdownSetting();
    expect(find.text('Disable Markdown'), findsOneWidget);
    expect(find.byType(CheckedPopupMenuItem<String>), findsNothing);
    for (final action in {
      'Refresh': Icons.refresh,
      'Disable Markdown': Icons.code_off,
      'Room details': Icons.info_outline,
      'Favorites': Icons.star_border,
      'Settings': Icons.settings_outlined,
    }.entries) {
      final item = find.ancestor(
          of: find.text(action.key),
          matching: find.byType(PopupMenuItem<String>));
      final icon =
          find.descendant(of: item, matching: find.byIcon(action.value));
      expect(icon, findsOneWidget);
      expect(tester.widget<Icon>(icon).size, 20);
      expect(
          find.descendant(
              of: item,
              matching: find.byWidgetPredicate(
                  (widget) => widget is SizedBox && widget.width == 12)),
          findsOneWidget);
    }
    await tester.tap(setting);
    await settle(tester);
    expect(find.text('**Markdown message**'), findsOneWidget);
    expect(renderedMarkdown(), findsNothing);
    await tester.tap(find.byTooltip('Conversation options'));
    await tester.pumpAndSettle();
    expect(find.text('Enable Markdown'), findsOneWidget);
    expect(find.byIcon(Icons.code), findsOneWidget);
    await tester.tap(setting);
    await settle(tester);
    expect(renderedMarkdown(), findsOneWidget);
    expect(find.text('**Markdown message**'), findsNothing);
  });

  testWidgets('Markdown preference persists after closing and reopening chat',
      (tester) async {
    await withDatabases(tester, () async {
      await showRoom(tester);
      await toggleMarkdown(tester);
      expect(find.text('**Markdown message**'), findsOneWidget);
      await tester.pumpWidget(const SizedBox.shrink());
      await tester.pumpAndSettle();
      var settingsClosed = false;
      final closingSettings = app.settingsDatabase!.close().then((_) {
        settingsClosed = true;
      });
      for (var i = 0; i < 50 && !settingsClosed; i++) {
        await settle(tester);
      }
      expect(settingsClosed, isTrue,
          reason: 'Hive settings close must finish before reopening from disk');
      await closingSettings;
      await tester.runAsync(() async {
        app.settingsDatabase = await Hive.openBox<dynamic>('redesign-settings');
      });
      await showRoom(tester);
      expect(find.text('**Markdown message**'), findsOneWidget);
      expect(renderedMarkdown(), findsNothing);
      await toggleMarkdown(tester);
      expect(renderedMarkdown(), findsOneWidget);
    });
  });

  testWidgets('empty chat persists its Markdown preference after reopening',
      (tester) async {
    transport.emptyRoom = true;
    await withDatabases(tester, () async {
      await showRoom(tester);
      expect(find.text('Start the conversation'), findsOneWidget);
      await toggleMarkdown(tester);
      await tester.pumpWidget(const SizedBox.shrink());
      await tester.pumpAndSettle();
      await showRoom(tester);
      expect(find.text('Start the conversation'), findsOneWidget);
      await tester.tap(find.byTooltip('Conversation options'));
      await tester.pumpAndSettle();
      expect(find.text('Enable Markdown'), findsOneWidget);
    });
  });

  testWidgets('switching rooms reloads each rooms own Markdown setting',
      (tester) async {
    await withDatabases(tester, () async {
      await showRoom(tester);
      await toggleMarkdown(tester);
      await showRoom(tester, room: 'room-b');
      expect(renderedMarkdown(), findsOneWidget);
      expect(find.text('**Markdown message**'), findsNothing);
      await showRoom(tester);
      expect(find.text('**Markdown message**'), findsOneWidget);
      expect(renderedMarkdown(), findsNothing);
    });
  });

  testWidgets('Markdown settings are isolated by verified account identity',
      (tester) async {
    await withDatabases(tester, () async {
      await showRoom(tester);
      await toggleMarkdown(tester);
      await tester.pumpWidget(const SizedBox.shrink());
      await tester.pumpAndSettle();
      app.currentAccountGeneration++;
      transport.accountId = 'second-account';
      await showRoom(tester);
      expect(renderedMarkdown(), findsOneWidget);
      expect(find.text('**Markdown message**'), findsNothing);
      await tester.pumpWidget(const SizedBox.shrink());
      await tester.pumpAndSettle();
      app.currentAccountGeneration++;
      transport.accountId = 'me';
      await showRoom(tester);
      expect(find.text('**Markdown message**'), findsOneWidget);
    });
  });

  testWidgets('unverified account cannot read or overwrite persisted Markdown',
      (tester) async {
    await withDatabases(tester, () async {
      await showRoom(tester);
      await toggleMarkdown(tester);
      await tester.pumpWidget(const SizedBox.shrink());
      await tester.pumpAndSettle();
      app.currentAccountGeneration++;
      transport.accountGate = Completer<ResponseBody>();
      await showRoom(tester);
      expect(renderedMarkdown(), findsNothing);
      await toggleMarkdown(tester);
      await toggleMarkdown(tester);
      transport.accountGate!.complete(MessageTransport.jsonResponse({
        'id': 'me',
        'emails': ['me@example.com'],
        'displayName': 'My real name',
      }));
      await settle(tester);
      expect(find.text('**Markdown message**'), findsOneWidget);
      expect(renderedMarkdown(), findsNothing);
    });
  });

  testWidgets('message context menu toggles Markdown and preserves Copy Delete',
      (tester) async {
    await showRoom(tester);
    await tester.longPress(renderedMarkdown());
    await tester.pumpAndSettle();
    expect(find.text('Copy'), findsOneWidget);
    expect(find.text('Delete'), findsOneWidget);
    expect(find.text('Disable Markdown'), findsOneWidget);
    expect(find.byIcon(Icons.code_off), findsOneWidget);
    await tester.tap(find.text('Disable Markdown'));
    await settle(tester);
    expect(find.text('**Markdown message**'), findsOneWidget);
    expect(find.text('Copy'), findsNothing);
    await tester.tap(find.text('**Markdown message**'),
        buttons: kSecondaryMouseButton);
    await tester.pumpAndSettle();
    expect(find.text('Copy'), findsOneWidget);
    expect(find.text('Delete'), findsOneWidget);
    expect(find.text('Enable Markdown'), findsOneWidget);
    expect(find.byIcon(Icons.code), findsOneWidget);
    await tester.tap(find.text('Enable Markdown'));
    await settle(tester);
    expect(renderedMarkdown(), findsOneWidget);
  });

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
    expect(renderedMarkdown(), findsOneWidget);
    expect(transport.requests.where((r) => r.method == 'DELETE'), hasLength(1));
    transport.deleting!.complete(ResponseBody.fromString('', 204));
    await settle(tester);
    expect(renderedMarkdown(), findsNothing);
    expect(find.text('Incoming in room-a'), findsOneWidget);
  });

  testWidgets(
      'HTTP delete failure retains message and shows retry without replacing thread',
      (tester) async {
    await showRoom(tester);
    transport.failDelete = true;
    bloc.add(const DeleteMessage('own'));
    await settle(tester);
    expect(renderedMarkdown(), findsOneWidget);
    expect(find.text('Incoming in room-a'), findsOneWidget);
    expect(
        find.text('Message could not be deleted. Try again.'), findsOneWidget);
    transport.failDelete = false;
    await tester.tap(find.text('Retry delete'));
    await settle(tester);
    expect(renderedMarkdown(), findsNothing);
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
    expect(renderedMarkdown(), findsOneWidget);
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
    expect(renderedMarkdown(), findsOneWidget);
  });

  testWidgets('bubbles wait for identity and first appear on the correct side',
      (tester) async {
    transport.accountGate = Completer<ResponseBody>();
    await showRoom(tester);
    expect(bloc.state, isA<MessagesLoaded>());
    for (var frame = 0; frame < 3; frame++) {
      expect(find.byKey(const ValueKey('incoming-message-own')), findsNothing);
      expect(find.byKey(const ValueKey('own-message-own')), findsNothing);
      expect(find.text('Incoming in room-a'), findsNothing);
      await tester.pump(const Duration(milliseconds: 100));
    }
    transport.accountGate!.complete(MessageTransport.jsonResponse({
      'id': 'me',
      'emails': ['me@example.com'],
      'displayName': 'My real name',
    }));
    await settle(tester);
    final own = find.byKey(const ValueKey('own-message-own'));
    final incoming = find.byKey(const ValueKey('incoming-message-incoming'));
    expect(tester.widget<Align>(own).alignment, Alignment.centerRight);
    expect(tester.widget<Align>(incoming).alignment, Alignment.centerLeft);
    final ownPosition = tester.getTopLeft(own);
    await settle(tester);
    expect(tester.getTopLeft(own), ownPosition);
    expect(find.byKey(const ValueKey('incoming-message-own')), findsNothing);
  });

  testWidgets('identity failure keeps bubbles hidden and can retry',
      (tester) async {
    transport.failAccount = true;
    await showRoom(tester);
    expect(find.text('Incoming in room-a'), findsNothing);
    expect(renderedMarkdown(), findsNothing);
    expect(find.text('Unable to identify your account'), findsOneWidget);
    transport.failAccount = false;
    await tester.tap(find.text('Retry account'));
    await settle(tester);
    expect(find.byKey(const ValueKey('own-message-own')), findsOneWidget);
    expect(find.byKey(const ValueKey('incoming-message-incoming')),
        findsOneWidget);
    expect(transport.requests.where((request) => request.path == '/messages'),
        hasLength(1));
  });

  testWidgets('invalid identity does not paint provisional bubbles',
      (tester) async {
    transport.accountId = ' ';
    await showRoom(tester);
    expect(find.text('Incoming in room-a'), findsNothing);
    expect(renderedMarkdown(), findsNothing);
    expect(find.text('Unable to identify your account'), findsOneWidget);
  });

  testWidgets(
      'identity timeout offers retry without painting incoming defaults',
      (tester) async {
    transport.accountGate = Completer<ResponseBody>();
    await showRoom(tester);
    await tester.pump(const Duration(seconds: 16));
    expect(find.text('Incoming in room-a'), findsNothing);
    expect(find.text('Unable to identify your account'), findsOneWidget);
    final expired = transport.accountGate!;
    transport.accountGate = null;
    await tester.tap(find.text('Retry account'));
    await settle(tester);
    expect(find.byKey(const ValueKey('own-message-own')), findsOneWidget);
    expired.complete(MessageTransport.jsonResponse({'id': 'wrong-account'}));
    await settle(tester);
    expect(find.byKey(const ValueKey('own-message-own')), findsOneWidget);
    expect(find.byKey(const ValueKey('incoming-message-own')), findsNothing);
  });

  testWidgets('unverified prior-account Hive identity cannot grant ownership',
      (tester) async {
    await withDatabases(tester, () async {
      await tester.runAsync(() async {
        app.currentUserDatabase =
            await Hive.openBox<dynamic>('redesign-account');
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
  });

  testWidgets('late account lookup after identity reset cannot grant ownership',
      (tester) async {
    transport.accountGate = Completer<ResponseBody>();
    await showRoom(tester);
    final expired = transport.accountGate!;
    app.currentAccountGeneration++;
    transport.accountGate = Completer<ResponseBody>();
    await showRoom(tester);
    expect(transport.requests.where((request) => request.path == '/people/me'),
        hasLength(2));
    expired.complete(MessageTransport.jsonResponse({
      'id': 'me',
      'emails': ['me@example.com'],
      'displayName': 'Expired account',
    }));
    await settle(tester);
    expect(find.byKey(const ValueKey('own-message-own')), findsNothing);
    expect(find.byKey(const ValueKey('incoming-message-own')), findsNothing);
    expect(find.text('Expired account'), findsNothing);
    transport.accountGate!.complete(MessageTransport.jsonResponse({
      'id': 'me',
      'emails': ['me@example.com'],
      'displayName': 'Current account',
    }));
    await settle(tester);
    // This old thread controller is invalidated at the account boundary;
    // a fresh identity must not relabel its previous account's history.
    expect(find.byKey(const ValueKey('own-message-own')), findsNothing);
    expect(find.byKey(const ValueKey('incoming-message-own')), findsNothing);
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
    expect(renderedMarkdown(), findsNothing);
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
    expect(renderedMarkdown(), findsNothing);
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
