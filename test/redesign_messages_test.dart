import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:ui' as ui;

import 'package:dio/dio.dart';
import 'package:webexlite/core/theme/material_compat.dart';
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
import 'package:webexapis/routes/messages/model.dart';
import 'package:webexapis/webexapis.dart';
import 'package:webexlite/core/services/message_history_pages.dart';
import 'package:webexlite/init.dart' as app;
import 'package:webexlite/core/accounts/account_coordinator.dart';
import 'package:webexlite/core/accounts/account_model.dart';
import 'package:webexlite/core/accounts/account_storage.dart';
import 'package:webexlite/core/theme/app_theme.dart';
import 'package:webexlite/core/services/room_participants.dart';
import 'package:webexlite/core/services/message_drafts.dart';
import 'package:webexlite/screens/messages_page/mention_draft.dart';
import 'package:webexlite/screens/messages_page/bloc/messages_bloc.dart';
import 'package:webexlite/screens/messages_page/bloc/messages_event.dart';
import 'package:webexlite/screens/messages_page/bloc/messages_state.dart';
import 'package:webexlite/screens/messages_page/messages_page.dart';

bool _hasBoldSpan(InlineSpan span) =>
    (span.style?.fontWeight?.value ?? 0) >= FontWeight.w700.value ||
    (span is TextSpan && (span.children?.any(_hasBoldSpan) ?? false));

class _CanonicalAccounts extends Fake implements AccountCoordinator {
  _CanonicalAccounts(this.currentContext);
  @override
  final AccountContext currentContext;
  @override
  String get activeUid => currentContext.uid;
  @override
  bool get pendingCredentialRecovery => false;
}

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
  Completer<ResponseBody>? targetGate;
  String? targetText;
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
    if (options.path == '/messages/incoming') {
      if (targetGate != null) return targetGate!.future;
      return jsonResponse({
        'id': 'incoming',
        'roomId': room ?? 'room-a',
        'roomType': 'group',
        'personEmail': 'other@example.com',
        'text': targetText ?? 'Incoming in room-a',
        'created': '2026-11-28T06:00:00Z',
      });
    }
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
    app.accountCoordinator = null;
  });

  tearDown(() async {
    messageDrafts.detach();
    await messageDrafts.drain;
    await bloc.close();
    await mercury.close();
    dio.close(force: true);
    app.currentUserEmail = null;
    app.accountCoordinator = null;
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

  void canonicalIdentity(
      {WebexApis? owner,
      String id = 'me',
      String email = 'ME@example.com',
      String uid = '11111111-1111-4111-8111-111111111111'}) {
    final bound = owner ?? api;
    final record = AccountRecord(
        uid: uid,
        userId: id,
        userEmail: email,
        displayName: 'Saved account',
        token: api.token,
        authState: AccountAuthState.signedIn);
    app.accountCoordinator = _CanonicalAccounts(AccountContext(
        uid: uid,
        epoch: app.currentAccountGeneration,
        api: bound,
        storage: AccountBoxes({}),
        account: record));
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
    if (transport.targetGate?.isCompleted == false) return;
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
      Message? initialMessage,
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
                  initialMessage: initialMessage,
                  onBack: onBack)),
        ),
      ),
    ));
    await settle(tester);
    await drainDatabases(tester);
  }

  Finder getDraft() => find.byKey(const ValueKey('message-draft'));
  Finder getSend() => find.byTooltip('Send message');

  Future<void> withDrafts(
      WidgetTester tester, Future<void> Function() body) async {
    await withDatabases(tester, () async {
      const uid = '11111111-1111-4111-8111-111111111111';
      final drafts = await tester.runAsync(
          () => Hive.openBox<dynamic>(AccountStorage.namespace(uid, 'drafts')));
      canonicalIdentity();
      final original = app.accountCoordinator!.currentContext!;
      app.accountCoordinator = _CanonicalAccounts(AccountContext(
          uid: original.uid,
          epoch: original.epoch,
          api: original.api,
          storage: AccountBoxes({'drafts': drafts!}),
          account: original.account));
      messageDrafts.bind(accountUid: uid, box: drafts);
      try {
        await body();
      } finally {
        messageDrafts.detach();
      }
    });
  }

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

  testWidgets('compact header keeps search and moves unread into overflow',
      (tester) async {
    tester.view.physicalSize = const Size(390, 800);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);
    await showRoom(tester);
    expect(find.byTooltip('Search conversation'), findsOneWidget);
    expect(find.byTooltip('Unread messages'), findsNothing);
    expect(find.byTooltip('Conversation options'), findsOneWidget);
    await tester.tap(find.byTooltip('Conversation options'));
    await tester.pumpAndSettle();
    final unreadItem =
        find.widgetWithText(PopupMenuItem<String>, 'Unread messages');
    expect(tester.widget<PopupMenuItem<String>>(unreadItem).enabled, isFalse);
    expect(tester.takeException(), isNull);
  });

  testWidgets('embedded conversation exposes the same back action as mobile',
      (tester) async {
    var backs = 0;
    await showRoom(tester, embedded: true, onBack: () => backs++);
    final back = find.byTooltip('Back to messages');
    expect(back, findsOneWidget);
    expect(find.descendant(of: back, matching: find.byType(BackButtonIcon)),
        findsOneWidget);
    await tester.tap(back);
    expect(backs, 1);
  });

  testWidgets('conversation search uses result rows that open message context',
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
    final result = find.byKey(const ValueKey('message-search-result-incoming'));
    expect(result, findsOneWidget);
    expect(
        find.byKey(const ValueKey('incoming-message-incoming')), findsNothing);
    await tester.tap(result);
    await settle(tester);
    expect(find.text('Message context'), findsOneWidget);
    expect(
        find.byKey(const ValueKey('unread-target-incoming')), findsOneWidget);
    expect(tester.takeException(), isNull);
  });

  testWidgets('search results show readable Markdown-only message previews',
      (tester) async {
    await showRoom(tester);
    await tester.tap(find.byTooltip('Search conversation'));
    await tester.pumpAndSettle();
    final field = find.byWidgetPredicate((widget) =>
        widget is TextField &&
        widget.decoration?.hintText == 'Search this conversation');
    await tester.enterText(field, 'Markdown');
    await tester.testTextInput.receiveAction(TextInputAction.search);
    await settle(tester);
    final result = find.byKey(const ValueKey('message-search-result-own'));
    expect(result, findsOneWidget);
    expect(
        find.descendant(
            of: result, matching: find.text('**Markdown message**')),
        findsOneWidget);
    expect(find.descendant(of: result, matching: find.text('Attachment')),
        findsNothing);
  });

  testWidgets('canonical target navigation does not wait for background me',
      (tester) async {
    canonicalIdentity();
    transport.accountGate = Completer<ResponseBody>();
    transport.targetText =
        List.generate(100, (i) => 'Long target line $i').join('\n');
    try {
      await showRoom(tester,
          initialMessage: Message.fromJson({
            'id': 'incoming',
            'roomId': 'room-a',
            'roomType': 'group',
            'text': 'Incoming in room-a',
            'created': '2026-11-28T06:00:00Z',
          }));
      final target = find.byKey(const ValueKey('unread-target-incoming'));
      expect(target, findsOneWidget);
      await tester.pumpAndSettle();
      final list = tester.widget<ListView>(
          find.ancestor(of: target, matching: find.byType(ListView)).first);
      final controller = list.controller!;
      expect(controller.position.maxScrollExtent, greaterThan(100));
      controller.jumpTo(controller.position.maxScrollExtent * .6);
      // Drain any already-started navigation animation while /me is still held.
      await settle(tester);
      await tester.pumpAndSettle();
      final position = controller.offset;
      transport.accountGate!.complete(MessageTransport.jsonResponse({
        'id': 'me',
        'emails': ['me@example.com']
      }));
      await settle(tester);
      expect(controller.offset, closeTo(position, .1),
          reason:
              'A late metadata refresh must not finish an old jump after the user has scrolled');
    } finally {
      if (!transport.accountGate!.isCompleted) {
        transport.accountGate!
            .complete(MessageTransport.jsonResponse({'id': 'me'}));
      }
      await settle(tester);
    }
  });

  testWidgets('initial search target displays while history is held',
      (tester) async {
    transport.refreshGate = Completer<void>();
    await tester.pumpWidget(Provider<WebexApis>.value(
        value: api,
        child: BlocProvider<MessagesBloc>.value(
            value: bloc,
            child: MaterialApp(
                home: MessagesPage(
                    roomId: 'room-a',
                    roomTitle: 'Project studio',
                    roomType: 'group',
                    initialMessage: Message.fromJson({
                      'id': 'incoming',
                      'roomType': 'group',
                      'roomId': 'room-a',
                      'text': 'Incoming in room-a',
                      'created': '2026-11-28T06:00:00Z',
                    }))))));
    for (var i = 0; i < 10; i++) {
      await tester.runAsync(
          () => Future<void>.delayed(const Duration(milliseconds: 15)));
      await tester.pump(const Duration(milliseconds: 100));
    }
    expect(
        find.byKey(const ValueKey('unread-target-incoming')), findsOneWidget);
    expect(find.text('Message unavailable. Please try again.'), findsNothing);
    transport.refreshGate!.complete();
    await settle(tester);
    expect(tester.takeException(), isNull);
  });

  testWidgets('new search cancels a pending result navigation', (tester) async {
    await showRoom(tester);
    await tester.tap(find.byTooltip('Search conversation'));
    await tester.pumpAndSettle();
    final search = find.byWidgetPredicate((widget) =>
        widget is TextField &&
        widget.decoration?.hintText == 'Search this conversation');
    await tester.enterText(search, 'Incoming');
    await tester.testTextInput.receiveAction(TextInputAction.search);
    await settle(tester);
    transport.targetGate = Completer<ResponseBody>();
    await tester
        .tap(find.byKey(const ValueKey('message-search-result-incoming')));
    await tester.pump();
    await tester.enterText(search, 'missing');
    await tester.testTextInput.receiveAction(TextInputAction.search);
    await settle(tester);
    transport.targetGate!.complete(MessageTransport.jsonResponse({
      'id': 'incoming',
      'roomType': 'group',
      'roomId': 'room-a',
      'personEmail': 'other@example.com',
      'text': 'Incoming in room-a',
      'created': '2026-11-28T06:00:00Z',
    }));
    await settle(tester);
    expect(find.text('Message context'), findsNothing);
    expect(find.text('No matching messages'), findsOneWidget);
    expect(tester.takeException(), isNull);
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

  testWidgets('conversation Refresh reloads history from the menu',
      (tester) async {
    await showRoom(tester);
    int historyRequests() => transport.requests
        .where((request) =>
            request.method == 'GET' &&
            request.queryParameters['roomId'] == 'room-a')
        .length;
    final before = historyRequests();
    expect(before, greaterThan(0));
    expect(find.byTooltip('Refresh conversation'), findsNothing);
    expect(find.byTooltip('Settings'), findsNothing);
    expect(find.byTooltip('Disable Markdown'), findsNothing);
    await tester.tap(find.byTooltip('Conversation options'));
    await settle(tester);
    await tester.tap(find.text('Refresh'));
    await settle(tester);
    expect(historyRequests(), greaterThan(before));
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
      'Add to Favorites': Icons.star_border,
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
      final savedPreferences = app.settingsDatabase!.toMap();
      await tester.pumpWidget(const SizedBox.shrink());
      await tester.pumpAndSettle();
      app.currentAccountGeneration++;
      transport.failAccount = true;
      await showRoom(tester);
      // After the failed verification, the in-memory default must not read
      // the previous verified owner's persisted disabled preference.
      expect(renderedMarkdown(), findsOneWidget);
      await toggleMarkdown(tester);
      await toggleMarkdown(tester);
      expect(app.settingsDatabase!.toMap(), savedPreferences);
      transport.failAccount = false;
      await tester.tap(find.text('Retry account'));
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

  testWidgets('unsent room draft survives conversation removal and reopening',
      (tester) async {
    await withDrafts(tester, () async {
      await showRoom(tester);
      await tester.enterText(getDraft(), 'Unsent room draft');
      await tester.pump();
      await tester.pumpWidget(const SizedBox.shrink());
      await showRoom(tester);
      expect(tester.widget<TextField>(getDraft()).controller!.text,
          'Unsent room draft');
    });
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
    expect(find.text('Message not sent. Your draft is still here.'),
        findsOneWidget);
    transport.failSend = false;
    await tester.tap(find.text('Retry'));
    await settle(tester);
    expect(tester.widget<TextField>(getDraft()).controller!.text, isEmpty);
  });

  Future<void> openReplyThread(WidgetTester tester) async {
    transport.withMarkdownReply = true;
    await showRoom(tester);
    await tester.tap(find.text('View replies'));
    await settle(tester);
    expect(find.byKey(const ValueKey('reply-to-own')), findsOneWidget);
    expect(find.byKey(const ValueKey('reply-to-reply')), findsNothing);
  }

  Future<void> selectThreadReply(WidgetTester tester) async {
    await tester.ensureVisible(find.byKey(const ValueKey('reply-to-own')));
    await tester.tap(find.byKey(const ValueKey('reply-to-own')));
    await tester.pump();
    expect(find.text('Replying in thread'), findsOneWidget);
  }

  testWidgets('canonical chat and thread targets restore separate drafts',
      (tester) async {
    await withDrafts(tester, () async {
      await openReplyThread(tester);
      await tester.enterText(getDraft(), 'Room unsent');
      await tester.pump();
      await selectThreadReply(tester);
      expect(tester.widget<TextField>(getDraft()).controller!.text, isEmpty);
      await tester.enterText(getDraft(), 'Thread unsent');
      await tester.pump();
      await tester.tap(find.byTooltip('Cancel thread reply'));
      await tester.pump();
      expect(
          tester.widget<TextField>(getDraft()).controller!.text, 'Room unsent');
      await selectThreadReply(tester);
      expect(tester.widget<TextField>(getDraft()).controller!.text,
          'Thread unsent');
      await tester.pumpWidget(const SizedBox.shrink());
      await showRoom(tester, room: 'room-b');
      expect(tester.widget<TextField>(getDraft()).controller!.text, isEmpty);
      await tester.enterText(getDraft(), 'Other room');
      await tester.pumpWidget(const SizedBox.shrink());
      await showRoom(tester);
      expect(
          tester.widget<TextField>(getDraft()).controller!.text, 'Room unsent');
    });
  });

  testWidgets('failed canonical send keeps durable draft after reopening',
      (tester) async {
    await withDrafts(tester, () async {
      transport.failSend = true;
      await showRoom(tester);
      await tester.enterText(getDraft(), 'Keep after failed send');
      await tester.pump();
      await tester.tap(getSend());
      await settle(tester);
      expect(transport.requests.where((request) => request.method == 'POST'),
          hasLength(1));
      await tester.pumpWidget(const SizedBox.shrink());
      await showRoom(tester);
      expect(tester.widget<TextField>(getDraft()).controller!.text,
          'Keep after failed send');
    });
  });

  testWidgets('late success cannot erase newer remounted canonical draft',
      (tester) async {
    await withDrafts(tester, () async {
      await showRoom(tester);
      transport.sending = Completer<ResponseBody>();
      await tester.enterText(getDraft(), 'Submitted draft');
      await tester.pump();
      await tester.tap(getSend());
      for (var i = 0; i < 6; i++) {
        await tester.runAsync(
            () => Future<void>.delayed(const Duration(milliseconds: 15)));
        await tester.pump(const Duration(milliseconds: 100));
      }
      expect(transport.requests.where((request) => request.method == 'POST'),
          hasLength(1));
      await tester.pumpWidget(const SizedBox.shrink());
      await showRoom(tester);
      await tester.enterText(getDraft(), 'Newer keystrokes');
      await tester.pump();
      transport.sending!
          .complete(MessageTransport.jsonResponse({'id': 'sent'}));
      await settle(tester);
      expect(tester.widget<TextField>(getDraft()).controller!.text,
          'Newer keystrokes');
      await tester.pumpWidget(const SizedBox.shrink());
      await showRoom(tester);
      expect(tester.widget<TextField>(getDraft()).controller!.text,
          'Newer keystrokes');
    });
  });

  testWidgets('late success clears unchanged remounted canonical draft',
      (tester) async {
    await withDrafts(tester, () async {
      await showRoom(tester);
      transport.sending = Completer<ResponseBody>();
      await tester.enterText(getDraft(), 'Submitted draft');
      await tester.pump();
      await tester.tap(getSend());
      for (var i = 0; i < 6; i++) {
        await tester.runAsync(
            () => Future<void>.delayed(const Duration(milliseconds: 15)));
        await tester.pump(const Duration(milliseconds: 100));
      }
      expect(transport.requests.where((request) => request.method == 'POST'),
          hasLength(1));
      final owner = app.accountCoordinator!.currentContext!;
      final lease =
          messageDrafts.leaseFor(owner.uid, owner.storage.boxes['drafts']!)!;
      const target = DraftTarget('room-a');
      final submittedRevision = lease.read(target)!.revision;
      await tester.pumpWidget(const SizedBox.shrink());
      await showRoom(tester);
      expect(lease.read(target)!.revision, submittedRevision,
          reason: 'Remount/focus must not change the content revision');
      transport.sending!
          .complete(MessageTransport.jsonResponse({'id': 'sent'}));
      await settle(tester);
      expect(lease.read(target), isNull,
          reason: 'Confirmed send must remove its unchanged stored revision');
      expect(tester.widget<TextField>(getDraft()).controller!.text, isEmpty);
    });
  });

  List<Map<String, dynamic>> sentMessages() => transport.requests
      .where((request) => request.method == 'POST')
      .map((request) => Map<String, dynamic>.from(request.data as Map))
      .toList();

  testWidgets('thread reply action targets root and persists across sends',
      (tester) async {
    await openReplyThread(tester);
    await tester.enterText(getDraft(), 'Existing room draft');
    await tester.pump();
    await selectThreadReply(tester);
    expect(tester.widget<TextField>(getDraft()).controller!.text,
        'Existing room draft');
    await tester.tap(getSend());
    await settle(tester);
    expect(sentMessages().single,
        {'roomId': 'room-a', 'text': 'Existing room draft', 'parentId': 'own'});
    expect(find.text('Replying in thread'), findsOneWidget);
    expect(tester.widget<TextField>(getDraft()).controller!.text, isEmpty);
    await tester.enterText(getDraft(), 'Second reply');
    await tester.pump();
    await tester.tap(getSend());
    await settle(tester);
    expect(sentMessages().last,
        {'roomId': 'room-a', 'text': 'Second reply', 'parentId': 'own'});
    expect(find.text('Replying in thread'), findsOneWidget);
  });

  testWidgets('collapsing selected thread restores chat mode and keeps draft',
      (tester) async {
    await openReplyThread(tester);
    await selectThreadReply(tester);
    await tester.enterText(getDraft(), 'Keep draft when collapsing');
    await tester.pump();
    await tester.ensureVisible(find.text('Hide replies'));
    await tester.tap(find.text('Hide replies'));
    await tester.pump();
    expect(find.text('Replying in thread'), findsNothing);
    expect(tester.widget<TextField>(getDraft()).controller!.text,
        'Keep draft when collapsing');
    await tester.tap(getSend());
    await settle(tester);
    expect(sentMessages().single,
        {'roomId': 'room-a', 'text': 'Keep draft when collapsing'});
  });

  testWidgets('cancel thread reply preserves draft and sends to chat',
      (tester) async {
    await openReplyThread(tester);
    await tester.tap(find.byKey(const ValueKey('reply-to-own')));
    await tester.pump();
    expect(find.text('Replying in thread'), findsOneWidget);
    await tester.enterText(getDraft(), 'Keep draft when canceling');
    await tester.pump();
    await tester.tap(find.byTooltip('Cancel thread reply'));
    await tester.pump();
    expect(find.text('Replying in thread'), findsNothing);
    expect(tester.widget<TextField>(getDraft()).controller!.text,
        'Keep draft when canceling');
    await tester.tap(getSend());
    await settle(tester);
    expect(sentMessages().single['parentId'], isNull);
  });

  testWidgets('failed thread send retains target and retry sends same root',
      (tester) async {
    await openReplyThread(tester);
    await selectThreadReply(tester);
    transport.failSend = true;
    await tester.enterText(getDraft(), 'Retry in thread');
    await tester.pump();
    await tester.tap(getSend());
    await settle(tester);
    expect(find.text('Replying in thread'), findsOneWidget);
    expect(tester.widget<TextField>(getDraft()).controller!.text,
        'Retry in thread');
    transport.failSend = false;
    await tester.tap(find.text('Retry'));
    await settle(tester);
    expect(sentMessages(), hasLength(2));
    expect(sentMessages().every((message) => message['parentId'] == 'own'),
        isTrue);
    expect(find.text('Replying in thread'), findsOneWidget);
    expect(tester.widget<TextField>(getDraft()).controller!.text, isEmpty);
  });

  testWidgets('room switch clears thread target and old draft', (tester) async {
    await openReplyThread(tester);
    await selectThreadReply(tester);
    await tester.enterText(getDraft(), 'Old room reply');
    await tester.pump();
    await showRoom(tester, room: 'room-b');
    expect(find.text('Replying in thread'), findsNothing);
    expect(tester.widget<TextField>(getDraft()).controller!.text, isEmpty);
    await tester.enterText(getDraft(), 'New room message');
    await tester.pump();
    await tester.tap(getSend());
    await settle(tester);
    expect(sentMessages().single,
        {'roomId': 'room-b', 'text': 'New room message'});
  });

  testWidgets('account generation change clears thread target and old draft',
      (tester) async {
    final initialGeneration = app.currentAccountGeneration;
    addTearDown(() => app.currentAccountGeneration = initialGeneration);
    await openReplyThread(tester);
    await selectThreadReply(tester);
    await tester.enterText(getDraft(), 'Old account reply');
    await tester.pump();
    app.currentAccountGeneration++;
    await showRoom(tester);
    expect(find.text('Replying in thread'), findsNothing);
    expect(tester.widget<TextField>(getDraft()).controller!.text, isEmpty);
  });

  testWidgets('late thread send cannot clear draft after target cancel',
      (tester) async {
    await openReplyThread(tester);
    await selectThreadReply(tester);
    final sending = transport.sending = Completer<ResponseBody>();
    await tester.enterText(getDraft(), 'Pending thread reply');
    await tester.pump();
    await tester.tap(getSend());
    for (var i = 0; i < 6; i++) {
      await tester.runAsync(
          () => Future<void>.delayed(const Duration(milliseconds: 15)));
      await tester.pump(const Duration(milliseconds: 100));
    }
    expect(sentMessages().single['parentId'], 'own');
    await tester.tap(find.byTooltip('Cancel thread reply'));
    await tester.pump();
    expect(tester.widget<TextField>(getDraft()).readOnly, isTrue);
    sending.complete(MessageTransport.jsonResponse({'id': 'thread-sent'}));
    transport.sending = null;
    await settle(tester);
    expect(find.text('Replying in thread'), findsNothing);
    expect(tester.widget<TextField>(getDraft()).controller!.text,
        'Pending thread reply');
    await tester.enterText(getDraft(), 'Newer chat draft');
    await tester.pump();
    await tester.tap(getSend());
    await settle(tester);
    expect(
        sentMessages().last, {'roomId': 'room-a', 'text': 'Newer chat draft'});
  });

  testWidgets('thread target round trip invalidates pending send completion',
      (tester) async {
    await openReplyThread(tester);
    await selectThreadReply(tester);
    final sending = transport.sending = Completer<ResponseBody>();
    await tester.enterText(
        getDraft(), 'Keep this reply after target round trip');
    await tester.pump();
    await tester.tap(getSend());
    for (var i = 0; i < 6; i++) {
      await tester.runAsync(
          () => Future<void>.delayed(const Duration(milliseconds: 15)));
      await tester.pump(const Duration(milliseconds: 100));
    }
    expect(sentMessages().single['parentId'], 'own');
    await tester.tap(find.byTooltip('Cancel thread reply'));
    await tester.pump();
    await tester.ensureVisible(find.byKey(const ValueKey('reply-to-own')));
    await tester.tap(find.byKey(const ValueKey('reply-to-own')));
    await tester.pump();
    expect(find.text('Replying in thread'), findsOneWidget);
    expect(tester.widget<TextField>(getDraft()).readOnly, isTrue);
    sending.complete(MessageTransport.jsonResponse({'id': 'thread-sent'}));
    transport.sending = null;
    await settle(tester);
    expect(tester.widget<TextField>(getDraft()).controller!.text,
        'Keep this reply after target round trip');
    expect(tester.widget<TextField>(getDraft()).readOnly, isFalse);
    expect(find.text('Replying in thread'), findsOneWidget);
  });

  testWidgets('thread target changes preserve selected mention metadata',
      (tester) async {
    await openReplyThread(tester);
    await tester.enterText(getDraft(), 'Hi @Al');
    final draft = tester.widget<TextField>(getDraft()).controller!
        as MentionDraftController;
    draft.choose(const RoomParticipant(
        personId: 'person-alice',
        name: 'Alice',
        email: 'alice@example.invalid'));
    await tester.pump();
    await selectThreadReply(tester);
    await tester.tap(find.byTooltip('Cancel thread reply'));
    await tester.pump();
    await tester.tap(find.byKey(const ValueKey('reply-to-own')));
    await tester.pump();
    expect(tester.widget<TextField>(getDraft()).controller, same(draft));
    expect(draft.text, 'Hi @Alice ');
    await tester.tap(getSend());
    await settle(tester);
    expect(sentMessages().single, {
      'roomId': 'room-a',
      'text': 'Hi @Alice ',
      'parentId': 'own',
      'markdown': 'Hi <@personId:person-alice|Alice> '
    });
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
    await bloc.close();
    bloc = MessagesBloc(webexApis: api);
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
    await bloc.close();
    bloc = MessagesBloc(webexApis: api);
    await loadCachedRoom();
    final key = MessageHistoryPages.headKey('room-a');
    final before = jsonEncode(app.messagesDatabase!.get(key));
    expect(before, isNot('null'));
    const cachedAt = 1000;
    await app.messagesDatabase!.put('room-a_cached_at', cachedAt);
    transport.failDelete = true;
    final failed = bloc.stream.firstWhere(
        (state) => state is MessagesLoaded && state.deleteError != null);
    bloc.add(const DeleteMessage('own'));
    final loaded =
        await failed.timeout(const Duration(seconds: 3)) as MessagesLoaded;
    expect(jsonEncode(app.messagesDatabase!.get(key)), before);
    expect(app.messagesDatabase!.get('room-a_cached_at'), cachedAt);
    expect(loaded.messages.any((m) => m.id == 'own'), isTrue);
  });

  test('overlapping refresh cannot restore confirmed deletion in state or Hive',
      () async {
    await enableCache();
    await bloc.close();
    bloc = MessagesBloc(webexApis: api);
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
    final cached = await MessageHistoryPages(app.messagesHistory)
        .readPage(MessageHistoryPages.headKey('room-a'));
    expect(cached?.rows.any((item) => item['id'] == 'own') ?? false, isFalse);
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

  testWidgets(
      'canonical identity shows cached bubbles before held or offline me',
      (tester) async {
    // Warm the real bloc's retained history before opening its screen.
    // Persistent-cache hydration is covered by cache_first_bloc_test.dart.
    transport.ownText = 'Cached own message';
    transport.ownMarkdown = null;
    bloc.add(const LoadMessages('room-a'));
    await settle(tester);
    expect(bloc.state, isA<MessagesLoaded>());
    canonicalIdentity();
    transport.accountGate = Completer<ResponseBody>();
    transport.refreshGate = Completer<void>();
    try {
      await showRoom(tester);
      expect(find.text('Cached own message'), findsOneWidget);
      expect(find.byKey(const ValueKey('own-message-own')), findsOneWidget);
      expect(find.text('Preparing conversation…'), findsNothing);
      expect(transport.requests.where((r) => r.path == '/people/me'),
          hasLength(1));
      transport.accountGate!.complete(
          MessageTransport.jsonResponse({'message': 'offline'}, status: 503));
      transport.refreshGate!.complete();
      await settle(tester);
      expect(find.byKey(const ValueKey('own-message-own')), findsOneWidget);
      expect(find.text('Unable to identify your account'), findsNothing);
    } finally {
      if (!transport.accountGate!.isCompleted) {
        transport.accountGate!.complete(
            MessageTransport.jsonResponse({'message': 'offline'}, status: 503));
      }
      if (!transport.refreshGate!.isCompleted) {
        transport.refreshGate!.complete();
      }
      await settle(tester);
    }
  });

  testWidgets(
      'canonical identity normalizes email fallback without waiting for me',
      (tester) async {
    canonicalIdentity(id: 'canonical-person', email: '  ME@Example.Com ');
    transport.accountGate = Completer<ResponseBody>();
    try {
      await showRoom(tester);
      expect(find.byKey(const ValueKey('own-message-own')), findsOneWidget);
      expect(find.byKey(const ValueKey('incoming-message-incoming')),
          findsOneWidget);
    } finally {
      transport.accountGate!.complete(
          MessageTransport.jsonResponse({'message': 'offline'}, status: 503));
      await settle(tester);
    }
  });

  testWidgets('canonical account reuses fresh profile metadata without me call',
      (tester) async {
    canonicalIdentity();
    addTearDown(() => app.currentUserDatabase = null);
    await tester.runAsync(() async {
      Hive.init(directory.path);
      app.currentUserDatabase = await Hive.openBox('cached-self');
      await app.currentUserDatabase!.put('me', {
        'id': 'me',
        'emails': ['me@example.com'],
        'displayName': 'Cached identity',
      });
      await app.currentUserDatabase!.put('_personCacheTimes.v1', {
        'me': DateTime.now().millisecondsSinceEpoch,
      });
    });
    await showRoom(tester);
    expect(find.byKey(const ValueKey('own-message-own')), findsOneWidget);
    expect(transport.requests.where((r) => r.path == '/people/me'), isEmpty);
  });

  for (final shape in ['missing', 'null', 'malformed']) {
    testWidgets('canonical email survives successful me with $shape emails',
        (tester) async {
      canonicalIdentity(id: 'canonical-person');
      transport.accountGate = Completer<ResponseBody>();
      await showRoom(tester);
      expect(find.byKey(const ValueKey('own-message-own')), findsOneWidget);
      transport.accountGate!.complete(MessageTransport.jsonResponse({
        'id': 'canonical-person',
        if (shape == 'null') 'emails': null,
        if (shape == 'malformed') 'emails': 'not-a-list',
      }));
      await settle(tester);
      expect(tester.takeException(), isNull);
      expect(find.byKey(const ValueKey('own-message-own')), findsOneWidget);
      expect(find.byKey(const ValueKey('incoming-message-own')), findsNothing);
    });
  }

  testWidgets(
      'mismatched canonical API and global email cannot classify bubbles',
      (tester) async {
    final otherApi = WebexApis(customApiClient: DioApiClient(dio: dio));
    canonicalIdentity(owner: otherApi);
    app.currentUserEmail = 'me@example.com';
    transport.accountGate = Completer<ResponseBody>();
    try {
      await showRoom(tester);
      expect(find.byKey(const ValueKey('own-message-own')), findsNothing);
      expect(find.byKey(const ValueKey('incoming-message-own')), findsNothing);
      expect(find.byKey(const ValueKey('neutral-message-own')), findsNothing);
      expect(find.text('Preparing conversation…'), findsOneWidget);
    } finally {
      transport.accountGate!.complete(MessageTransport.jsonResponse({
        'id': 'me',
        'emails': ['me@example.com']
      }));
      await settle(tester);
    }
  });

  testWidgets(
      'late me cannot overwrite canonical identity after account and API switch',
      (tester) async {
    canonicalIdentity();
    transport.accountGate = Completer<ResponseBody>();
    await showRoom(tester);
    final oldResponse = transport.accountGate!;
    // The real account root keys its subtree by account; mirror that boundary.
    await tester.pumpWidget(const SizedBox.shrink());
    await tester.runAsync(bloc.close);
    app.currentAccountGeneration++;
    api = WebexApis(
        customApiClient: DioApiClient(dio: dio),
        token: api.token,
        mercuryClientFactory: (_) => TestMercury(mercury.stream));
    bloc = MessagesBloc(webexApis: api);
    canonicalIdentity(
        id: 'other',
        email: 'other@example.com',
        uid: '22222222-2222-4222-8222-222222222222');
    transport.accountGate = Completer<ResponseBody>();
    try {
      await showRoom(tester);
      expect(
          find.byKey(const ValueKey('incoming-message-own')), findsOneWidget);
      oldResponse.complete(MessageTransport.jsonResponse({
        'id': 'me',
        'emails': ['me@example.com'],
        'displayName': 'Expired account'
      }));
      await settle(tester);
      expect(
          find.byKey(const ValueKey('incoming-message-own')), findsOneWidget);
      expect(find.byKey(const ValueKey('own-message-own')), findsNothing);
      expect(find.text('Expired account'), findsNothing);
    } finally {
      if (!oldResponse.isCompleted) {
        oldResponse.complete(MessageTransport.jsonResponse({'id': 'me'}));
      }
      transport.accountGate!.complete(
          MessageTransport.jsonResponse({'message': 'offline'}, status: 503));
      await tester.pumpWidget(const SizedBox.shrink());
      await settle(tester);
    }
  });

  testWidgets(
      'verified legacy session identity survives remount with offline me',
      (tester) async {
    await showRoom(tester);
    expect(find.byKey(const ValueKey('own-message-own')), findsOneWidget);
    await tester.pumpWidget(const SizedBox.shrink());
    transport.accountGate = Completer<ResponseBody>();
    try {
      await showRoom(tester);
      expect(find.byKey(const ValueKey('own-message-own')), findsOneWidget);
      expect(find.text('Preparing conversation…'), findsNothing);
      transport.accountGate!.complete(
          MessageTransport.jsonResponse({'message': 'offline'}, status: 503));
      await settle(tester);
      expect(find.byKey(const ValueKey('own-message-own')), findsOneWidget);
      expect(find.text('Unable to identify your account'), findsNothing);
    } finally {
      if (!transport.accountGate!.isCompleted) {
        transport.accountGate!.complete(
            MessageTransport.jsonResponse({'message': 'offline'}, status: 503));
      }
      await tester.pumpWidget(const SizedBox.shrink());
      await settle(tester);
    }
  });

  testWidgets(
      'wrong background me cannot replace verified legacy session owner',
      (tester) async {
    await showRoom(tester);
    await tester.pumpWidget(const SizedBox.shrink());
    transport.accountGate = Completer<ResponseBody>();
    await showRoom(tester);
    transport.accountGate!.complete(MessageTransport.jsonResponse({
      'id': 'wrong-owner',
      'emails': ['other@example.com'],
      'displayName': 'Wrong returned owner',
    }));
    await settle(tester);
    expect(find.byKey(const ValueKey('own-message-own')), findsOneWidget);
    expect(find.byKey(const ValueKey('incoming-message-own')), findsNothing);
    expect(find.byKey(const ValueKey('own-message-incoming')), findsNothing);
    expect(find.text('Wrong returned owner'), findsNothing);
    await tester.pumpWidget(const SizedBox.shrink());
    transport.accountGate = null;
    transport.failAccount = true;
    await showRoom(tester);
    expect(find.byKey(const ValueKey('own-message-own')), findsOneWidget);
  });

  for (final boundary in ['api', 'generation', 'box', 'restore', 'recovery']) {
    testWidgets('verified legacy identity cannot cross $boundary boundary',
        (tester) async {
      await withDatabases(tester, () async {
        app.currentUserDatabase =
            await tester.runAsync(() => Hive.openBox('verified-self'));
        final generation = app.currentAccountGeneration;
        final restore = app.databaseRestoreInProgress.value;
        final control = app.restoreControlDatabase;
        try {
          await showRoom(tester);
          expect(find.byKey(const ValueKey('own-message-own')), findsOneWidget);
          await tester.pumpWidget(const SizedBox.shrink());
          if (boundary == 'api') {
            await tester.runAsync(bloc.close);
            api = WebexApis(
                customApiClient: DioApiClient(dio: dio),
                token: api.token,
                mercuryClientFactory: (_) => TestMercury(mercury.stream));
            bloc = MessagesBloc(webexApis: api);
          } else if (boundary == 'generation') {
            app.currentAccountGeneration++;
          } else if (boundary == 'box') {
            app.currentUserDatabase =
                await tester.runAsync(() => Hive.openBox('replacement-self'));
          } else if (boundary == 'restore') {
            app.databaseRestoreInProgress.value = true;
          } else {
            app.restoreControlDatabase =
                await tester.runAsync(() => Hive.openBox('identity-recovery'));
            await tester.runAsync(() => app.restoreControlDatabase!
                .put('pending', {'schemaVersion': 1, 'uids': <String>[]}));
          }
          transport.accountGate = Completer<ResponseBody>();
          await showRoom(tester);
          expect(find.byKey(const ValueKey('own-message-own')), findsNothing);
          expect(
              find.byKey(const ValueKey('incoming-message-own')), findsNothing);
          if (boundary == 'restore' || boundary == 'recovery') {
            expect(find.byKey(const ValueKey('neutral-message-own')),
                findsNothing);
          }
        } finally {
          await tester.pumpWidget(const SizedBox.shrink());
          if (transport.accountGate?.isCompleted == false) {
            transport.accountGate!.complete(MessageTransport.jsonResponse({
              'id': 'me',
              'emails': ['me@example.com']
            }));
          }
          await settle(tester);
          app.currentAccountGeneration = generation;
          app.databaseRestoreInProgress.value = restore;
          app.restoreControlDatabase = control;
        }
      });
    });
  }

  testWidgets('unverified cached me cannot bypass offline identity check',
      (tester) async {
    await withDatabases(tester, () async {
      app.currentUserDatabase =
          await tester.runAsync(() => Hive.openBox('unverified-self'));
      await tester.runAsync(() => app.currentUserDatabase!.put('me', {
            'id': 'me',
            'emails': ['me@example.com'],
          }));
      transport.failAccount = true;
      await showRoom(tester);
      expect(find.text('Unable to identify your account'), findsNothing);
      expect(find.byKey(const ValueKey('neutral-message-own')), findsOneWidget);
      expect(find.byKey(const ValueKey('own-message-own')), findsNothing);
      expect(find.byKey(const ValueKey('incoming-message-own')), findsNothing);
    });
  });

  testWidgets(
      'timeline waits for identity before positioning its first bubbles',
      (tester) async {
    transport.accountGate = Completer<ResponseBody>();
    await showRoom(tester);
    expect(bloc.state, isA<MessagesLoaded>());
    for (var frame = 0; frame < 3; frame++) {
      expect(find.byKey(const ValueKey('incoming-message-own')), findsNothing);
      expect(find.byKey(const ValueKey('own-message-own')), findsNothing);
      expect(find.byKey(const ValueKey('neutral-message-own')), findsNothing);
      expect(find.text('Preparing conversation…'), findsOneWidget);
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

  testWidgets('identity failure keeps neutral bubbles visible and can retry',
      (tester) async {
    transport.failAccount = true;
    await showRoom(tester);
    expect(find.text('Incoming in room-a'), findsOneWidget);
    expect(renderedMarkdown(), findsOneWidget);
    expect(find.byKey(const ValueKey('neutral-message-own')), findsOneWidget);
    expect(find.text('Unable to identify your account'), findsNothing);
    final captureDirectory =
        Platform.environment['WEBEXLITE_MESSAGE_CAPTURE_DIR'];
    if (captureDirectory != null) {
      await showRoom(tester, brightness: Brightness.dark);
      expect(find.byKey(const ValueKey('neutral-message-own')), findsOneWidget);
      final boundary = tester.renderObject<RenderRepaintBoundary>(
          find.byKey(const ValueKey('conversation-capture')));
      await tester.runAsync(() async {
        final image = await boundary.toImage();
        final bytes = await image.toByteData(format: ui.ImageByteFormat.png);
        await File('$captureDirectory/identity-unavailable.png')
            .writeAsBytes(bytes!.buffer.asUint8List());
        image.dispose();
      });
    }
    transport.failAccount = false;
    await tester.tap(find.text('Retry account'));
    await settle(tester);
    expect(find.byKey(const ValueKey('own-message-own')), findsOneWidget);
    expect(find.byKey(const ValueKey('incoming-message-incoming')),
        findsOneWidget);
    expect(transport.requests.where((request) => request.path == '/messages'),
        hasLength(1));
  });

  testWidgets('invalid identity cannot classify neutral bubbles',
      (tester) async {
    transport.accountId = ' ';
    await showRoom(tester);
    expect(find.text('Incoming in room-a'), findsOneWidget);
    expect(renderedMarkdown(), findsOneWidget);
    expect(find.byKey(const ValueKey('neutral-message-own')), findsOneWidget);
    expect(find.byKey(const ValueKey('own-message-own')), findsNothing);
    expect(find.text('Unable to identify your account'), findsNothing);
  });

  testWidgets(
      'identity timeout offers retry without painting incoming defaults',
      (tester) async {
    transport.accountGate = Completer<ResponseBody>();
    await showRoom(tester);
    await tester.pump(const Duration(seconds: 16));
    expect(find.text('Incoming in room-a'), findsOneWidget);
    expect(find.byKey(const ValueKey('neutral-message-own')), findsOneWidget);
    expect(find.text('Unable to identify your account'), findsNothing);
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
