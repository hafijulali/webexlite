import 'dart:async';
import 'dart:convert';

import 'package:dio/dio.dart';
import 'package:webexlite/core/theme/material_compat.dart';
import 'package:flutter/services.dart';
import 'package:flutter_bloc/flutter_bloc.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:packer/network/apiclient.dart';
import 'package:provider/provider.dart';
import 'package:webexapis/routes/messages/model.dart';
import 'package:webexapis/realtime/mercury_client.dart';
import 'package:webexapis/webexapis.dart';
import 'package:webexlite/screens/messages_page/bloc/messages_bloc.dart';
import 'package:webexlite/screens/messages_page/bloc/messages_event.dart';
import 'package:webexlite/screens/messages_page/bloc/messages_state.dart';
import 'package:webexlite/screens/messages_page/messages_page.dart';
import 'package:webexlite/screens/messages_page/thread_model.dart';
import 'package:webexlite/screens/messages_page/widgets/message_composer.dart';
import 'package:webexlite/init.dart' show currentAccountGeneration;
import 'package:webexlite/core/services/local_unread.dart';

class NavigationUnread extends LocalUnread {
  NavigationUnread(WebexApis api, this.pending) : super(api: api);
  final List<Message> pending;
  final acknowledged = <String>{};
  @override
  bool hasUnread(String roomId) => unreadPreviews(roomId).isNotEmpty;

  @override
  Future<void> prepareUnreadMessages(String roomId) async {}

  @override
  Iterable<Message> unreadPreviews(String roomId) =>
      pending.where((message) => message.roomId == roomId);

  void emit() => notifyListeners();
  @override
  void acknowledgeRendered(String roomId, Iterable<Message> messages) {
    acknowledged.addAll(messages.map((m) => m.id));
  }
}

class ThreadMercury implements MercuryClient {
  @override
  final Stream<Map<String, dynamic>> messages;
  ThreadMercury(this.messages);
  @override
  Future<void> connect(String token) async {}
  @override
  Future<void> disconnect() async {}
  @override
  Future<void> sendMessage(Map<String, dynamic> message) async {}
}

Map<String, dynamic> message(String id, int minute,
        {String? parent, String room = 'room'}) =>
    {
      'id': id,
      'roomId': room,
      'roomType': 'group',
      'text': id,
      'created': '2026-11-28T06:${minute.toString().padLeft(2, '0')}:00Z',
      if (parent != null) 'parentId': parent,
    };

void expectMetadataAction(
    WidgetTester tester, Finder action, String messageId) {
  final bubble = find.byWidgetPredicate((widget) =>
      widget.key == ValueKey('own-message-$messageId') ||
      widget.key == ValueKey('incoming-message-$messageId'));
  final timestamp = find.descendant(
      of: bubble,
      matching: find.byWidgetPredicate((widget) =>
          widget is Text &&
          RegExp(r'^\d{1,2}:\d{2}').hasMatch(widget.data ?? '')));
  expect(timestamp, findsOneWidget);
  expect(find.descendant(of: bubble, matching: action), findsOneWidget,
      reason: 'Thread actions belong to their message metadata.');
  final row = find.ancestor(of: timestamp, matching: find.byType(Row)).first;
  expect(find.descendant(of: row, matching: action), findsOneWidget);
  final timestampRect = tester.getRect(timestamp);
  final actionLabel = find.descendant(of: action, matching: find.byType(Text));
  final actionRect = tester.getRect(actionLabel);
  expect(actionRect.center.dy, closeTo(timestampRect.center.dy, 1));
  expect(actionRect.left, greaterThan(timestampRect.right));
  final button = tester.widget<TextButton>(action);
  expect(button.style!.textStyle!.resolve({})!.fontSize,
      tester.widget<Text>(timestamp).style!.fontSize);
  expect(tester.getSize(action).height, greaterThanOrEqualTo(48));
}

class ThreadTransport implements HttpClientAdapter {
  final requests = <RequestOptions>[];
  List<Map<String, dynamic>> room = [
    message('reply-new', 3, parent: 'root'),
    message('unrelated', 2),
    message('root', 0)
  ];
  bool failParent = false;
  final targets = <String, Map<String, dynamic>>{};
  Completer<void>? targetGate;
  String parentText = 'root';
  bool failReplies = false;
  int replyFailureStatus = 503;
  Object? replyBody;
  String? replyTransportError;
  List<Map<String, dynamic>>? firstReplies;
  bool hasOlder = true;
  Completer<void>? gate;
  Completer<void>? parentStarted;
  Completer<void>? repliesStarted;
  @override
  Future<ResponseBody> fetch(RequestOptions options, Stream<Uint8List>? stream,
      Future<void>? cancel) async {
    requests.add(options);
    Object body;
    var status = 200;
    String? next;
    if (options.path == '/people/me') {
      body = {
        'id': 'thread-account',
        'emails': ['reader@example.com']
      };
    } else if (targets.containsKey(options.path)) {
      body = targets[options.path]!;
      await targetGate?.future;
    } else if (options.path == '/messages/root') {
      final snapshot = {...message('root', 0), 'text': parentText};
      if (parentStarted != null && !parentStarted!.isCompleted) {
        parentStarted!.complete();
      }
      await gate?.future;
      body = snapshot;
      if (failParent) status = 404;
    } else if (options.queryParameters['parentId'] != null) {
      if (replyTransportError != null) {
        throw DioException(requestOptions: options, error: replyTransportError);
      }
      final older = options.queryParameters['cursor'] != null;
      body = replyBody ??
          {
            'items': older
                ? [
                    message('reply-old', 1, parent: 'root'),
                    message('reply-new', 3, parent: 'root')
                  ]
                : firstReplies ?? [message('reply-new', 3, parent: 'root')]
          };
      if (repliesStarted != null && !repliesStarted!.isCompleted) {
        repliesStarted!.complete();
      }
      await gate?.future;
      if (failReplies) status = replyFailureStatus;
      if (!older && hasOlder) {
        next =
            'https://webexapis.com/v1/messages?roomId=room&parentId=root&cursor=older';
      }
    } else {
      body = {'items': room};
    }
    return ResponseBody.fromString(jsonEncode(body), status, headers: {
      Headers.contentTypeHeader: [Headers.jsonContentType],
      if (next != null) 'link': ['<$next>; rel="next"'],
    });
  }

  @override
  void close({bool force = false}) {}
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  late ThreadTransport transport;
  late WebexApis api;
  late MessageThreads threads;
  late StreamController<Map<String, dynamic>> mercury;
  setUp(() {
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(
            const MethodChannel('plugins.flutter.io/path_provider'),
            (_) async => '/tmp');
    transport = ThreadTransport();
    mercury = StreamController<Map<String, dynamic>>.broadcast();
    final dio = Dio(BaseOptions(baseUrl: 'https://webexapis.com/v1'))
      ..httpClientAdapter = transport;
    api = WebexApis(
        customApiClient: DioApiClient(dio: dio),
        mercuryClientFactory: (_) => ThreadMercury(mercury.stream));
    threads = MessageThreads(api: api, roomId: 'room');
  });
  tearDown(() async {
    threads.dispose();
    await mercury.close();
  });

  test('automatic expansion defaults off and probes only known threads',
      () async {
    final history = transport.room.map(Message.fromJson).toList();
    threads.updateMessages(history);
    expect(threads.thread('root').expanded, isFalse);
    expect(transport.requests, isEmpty);
    transport.repliesStarted = Completer<void>();
    threads.updateMessages(history, expandThreads: true);
    expect(threads.thread('root').expanded, isTrue);
    expect(threads.thread('unrelated').expanded, isFalse);
    await transport.repliesStarted!.future.timeout(const Duration(seconds: 3));
    expect(
        transport.requests
            .where((r) => r.queryParameters['parentId'] == 'root'),
        hasLength(1));
    expect(
        transport.requests
            .where((r) => r.queryParameters['parentId'] == 'unrelated'),
        isEmpty);
    threads.updateMessages(history, expandThreads: true);
    await Future<void>.delayed(Duration.zero);
    expect(
        transport.requests
            .where((r) => r.queryParameters['parentId'] == 'root'),
        hasLength(1),
        reason: 'Rebuilds do not reload already expanded replies');
    await threads.open('root');
    threads.updateMessages(history, expandThreads: true);
    expect(threads.thread('root').expanded, isFalse,
        reason: 'A manual Hide survives rebuilds while the setting stays on');
    threads.updateMessages(history, expandThreads: false);
    expect(threads.thread('root').expanded, isFalse);
    threads.updateMessages(history, expandThreads: true);
    expect(threads.thread('root').expanded, isTrue);
    threads.updateMessages(history, expandThreads: false);
    expect(threads.thread('root').expanded, isFalse,
        reason: 'Disabling the preference collapses previously expanded threads');
  });

  Future<void> settle(WidgetTester tester) async {
    for (var i = 0; i < 6; i++) {
      await tester.runAsync(
          () => Future<void>.delayed(const Duration(milliseconds: 15)));
      await tester.pump(const Duration(milliseconds: 100));
    }
    await tester.pumpAndSettle(const Duration(milliseconds: 100),
        EnginePhase.sendSemanticsUpdate, const Duration(seconds: 10));
  }

  Future<void> showRoom(WidgetTester tester, MessagesBloc bloc,
      {String room = 'room', LocalUnread? unread}) async {
    await tester.pumpWidget(Provider<WebexApis?>.value(
        value: api,
        child: ListenableProvider<LocalUnread?>.value(
            value: unread,
            child: BlocProvider.value(
                value: bloc,
                child: MaterialApp(
                    home: MessagesPage(
                        roomId: room,
                        roomTitle: 'Thread room',
                        roomType: 'group'))))));
    await settle(tester);
  }

  testWidgets(
      'unread picker reveals a verified old reply in its parent context',
      (tester) async {
    transport.room = [message('unrelated', 2)];
    final old = {
      ...message('reply-old', 1, parent: 'root'),
      'text': 'Old unread reply'
    };
    transport.targets['/messages/reply-old'] = old;
    final unread = NavigationUnread(api, [Message.fromJson(old)]);
    final bloc = MessagesBloc(webexApis: api);
    await showRoom(tester, bloc, unread: unread);
    expect(find.byTooltip('Unread messages'), findsOneWidget);
    await tester.tap(find.byTooltip('Unread messages'));
    await settle(tester);
    expect(find.text('Unread messages'), findsWidgets);
    expect(find.text('Old unread reply'), findsOneWidget);
    expect(unread.acknowledged, isNot(contains('reply-old')));
    await tester.tap(find.text('Old unread reply'));
    await settle(tester);
    expect(find.text('Back to conversation'), findsOneWidget);
    expect(
        find.byKey(const ValueKey('unread-target-reply-old')), findsOneWidget);
    expect(find.text('Old unread reply'), findsOneWidget);
    expect(find.text('root'), findsOneWidget);
    expect(unread.acknowledged, contains('reply-old'));
    await tester.tap(find.text('Back to conversation'));
    await settle(tester);
    expect(find.text('unrelated'), findsOneWidget);
    await tester.pumpWidget(const SizedBox.shrink());
    await tester.runAsync(() => bloc.close());
    unread.dispose();
  });

  testWidgets(
      'cached offscreen bubbles and unread picker previews are not read',
      (tester) async {
    transport.room = List.generate(25, (i) => message('row-$i', i));
    final unread =
        NavigationUnread(api, [Message.fromJson(message('old-unread', 0))]);
    final bloc = MessagesBloc(webexApis: api);
    await showRoom(tester, bloc, unread: unread);
    final viewport = tester.getRect(find.byType(ListView).first);
    var cached = 0;
    for (final item in transport.room) {
      final bubble = find.byKey(ValueKey('incoming-message-${item['id']}'),
          skipOffstage: false);
      if (bubble.evaluate().isNotEmpty &&
          !tester.getRect(bubble).overlaps(viewport)) {
        cached++;
        expect(unread.acknowledged, isNot(contains(item['id'])));
      }
    }
    expect(cached, greaterThan(0),
        reason: 'Exercise real lazy-list cache children.');
    await tester.tap(find.byTooltip('Unread messages'));
    await settle(tester);
    unread.acknowledged.clear();
    unread.emit();
    await tester.pump();
    expect(unread.acknowledged, isEmpty);
    await tester.pumpWidget(const SizedBox.shrink());
    unread.dispose();
    await tester.runAsync(() => bloc.close());
  });

  testWidgets('verified unread reply remains reachable when parent was deleted',
      (tester) async {
    transport.room = [message('unrelated', 2)];
    transport.failParent = true;
    final old = {
      ...message('reply-old', 1, parent: 'root'),
      'text': 'Reply with unavailable parent'
    };
    transport.targets['/messages/reply-old'] = old;
    final unread = NavigationUnread(api, [Message.fromJson(old)]);
    final bloc = MessagesBloc(webexApis: api);
    addTearDown(() async {
      await bloc.close();
      unread.dispose();
    });
    await showRoom(tester, bloc, unread: unread);
    await tester.tap(find.byTooltip('Unread messages'));
    await settle(tester);
    expect(unread.acknowledged, isNot(contains('reply-old')));
    await tester.tap(find.text('Reply with unavailable parent'));
    await settle(tester);
    expect(find.text('Original message unavailable'), findsOneWidget);
    expect(
        find.byKey(const ValueKey('unread-target-reply-old')), findsOneWidget);
    expect(find.text('Reply with unavailable parent'), findsOneWidget);
    expect(unread.acknowledged, contains('reply-old'));
    expect(find.text('Message unavailable. Please try again.'), findsNothing);
    await tester.pumpWidget(const SizedBox.shrink());
  });

  testWidgets('switching rooms dismisses the old unread picker',
      (tester) async {
    final unread =
        NavigationUnread(api, [Message.fromJson(message('old-unread', 0))]);
    final bloc = MessagesBloc(webexApis: api);
    await showRoom(tester, bloc, unread: unread);
    await tester.tap(find.byTooltip('Unread messages'));
    await settle(tester);
    expect(find.text('old-unread'), findsOneWidget);
    await showRoom(tester, bloc, unread: unread, room: 'other-room');
    expect(find.text('old-unread'), findsNothing);
    await tester.pumpWidget(const SizedBox.shrink());
    unread.dispose();
    await tester.runAsync(() => bloc.close());
  });

  testWidgets('unread reply in history expands its real thread idempotently',
      (tester) async {
    transport.targets['/messages/reply-new'] =
        message('reply-new', 3, parent: 'root');
    final unread = NavigationUnread(
        api, [Message.fromJson(transport.targets['/messages/reply-new']!)]);
    final bloc = MessagesBloc(webexApis: api);
    await showRoom(tester, bloc, unread: unread);
    for (var i = 0; i < 2; i++) {
      await tester.tap(find.byTooltip('Unread messages'));
      await settle(tester);
      await tester.tap(find.text('reply-new').last);
      await settle(tester);
      expect(find.text('Back to conversation'), findsNothing);
      expect(find.byKey(const ValueKey('unread-target-reply-new')),
          findsOneWidget);
      expect(find.text('Hide replies'), findsOneWidget);
    }
    await tester.pumpWidget(const SizedBox.shrink());
    unread.dispose();
    await tester.runAsync(() => bloc.close());
  });

  testWidgets('deleted unread target fails honestly and is not acknowledged',
      (tester) async {
    final unread =
        NavigationUnread(api, [Message.fromJson(message('gone', 0))]);
    final bloc = MessagesBloc(webexApis: api);
    await showRoom(tester, bloc, unread: unread);
    await tester.tap(find.byTooltip('Unread messages'));
    await settle(tester);
    await tester.tap(find.text('gone'));
    await settle(tester);
    expect(find.text('Message unavailable. Please try again.'), findsOneWidget);
    expect(find.byKey(const ValueKey('unread-target-gone')), findsNothing);
    expect(unread.acknowledged, isNot(contains('gone')));
    await tester.pumpWidget(const SizedBox.shrink());
    unread.dispose();
    await tester.runAsync(() => bloc.close());
  });

  testWidgets('room switch cancels in-flight unread navigation',
      (tester) async {
    transport.targets['/messages/old'] = message('old', 0);
    transport.targetGate = Completer<void>();
    final unread = NavigationUnread(api, [Message.fromJson(message('old', 0))]);
    final bloc = MessagesBloc(webexApis: api);
    await showRoom(tester, bloc, unread: unread);
    await tester.tap(find.byTooltip('Unread messages'));
    await settle(tester);
    await tester.tap(find.text('old'));
    await tester
        .runAsync(() => Future<void>.delayed(const Duration(milliseconds: 30)));
    await tester.pump();
    await showRoom(tester, bloc, unread: unread, room: 'other-room');
    transport.targetGate!.complete();
    await settle(tester);
    expect(find.byKey(const ValueKey('unread-target-old')), findsNothing);
    expect(find.text('Back to conversation'), findsNothing);
    expect(unread.acknowledged, isNot(contains('old')));
    await tester.pumpWidget(const SizedBox.shrink());
    unread.dispose();
    await tester.runAsync(() => bloc.close());
  });

  for (final width in [390.0, 1200.0]) {
    testWidgets(
        'edited unread target is reverified and highlighted at width $width',
        (tester) async {
      tester.view.physicalSize = Size(width, 800);
      tester.view.devicePixelRatio = 1;
      addTearDown(tester.view.resetPhysicalSize);
      addTearDown(tester.view.resetDevicePixelRatio);
      final old = {...message('edited', 0), 'text': 'Before edit'};
      transport.targets['/messages/edited'] = {
        ...old,
        'text': 'After edit',
        'updated': '2026-12-01T10:00:00Z'
      };
      final unread = NavigationUnread(api, [Message.fromJson(old)]);
      final bloc = MessagesBloc(webexApis: api);
      await showRoom(tester, bloc, unread: unread);
      if (width < 600) {
        expect(find.byTooltip('Unread messages'), findsNothing);
        await tester.tap(find.byTooltip('Conversation options'));
        await tester.pumpAndSettle();
        await tester.tap(find.text('Unread messages'));
      } else {
        await tester.tap(find.byTooltip('Unread messages'));
      }
      await settle(tester);
      await tester.tap(find.text('Before edit'));
      await settle(tester);
      expect(find.text('After edit'), findsOneWidget);
      expect(
          find.byKey(const ValueKey('unread-target-edited')), findsOneWidget);
      expect(tester.takeException(), isNull);
      await tester.pumpWidget(const SizedBox.shrink());
      unread.dispose();
      await tester.runAsync(() => bloc.close());
    });
  }

  testWidgets(
      'selecting unread exits search and acknowledges the visible target',
      (tester) async {
    transport.targets['/messages/old'] = message('old', 0);
    final unread = NavigationUnread(api, [Message.fromJson(message('old', 0))]);
    final bloc = MessagesBloc(webexApis: api);
    await showRoom(tester, bloc, unread: unread);
    await tester.tap(find.byTooltip('Search conversation'));
    await tester.pumpAndSettle();
    final search = find.byWidgetPredicate((w) =>
        w is TextField && w.decoration?.hintText == 'Search this conversation');
    await tester.enterText(search, 'anything');
    await tester.testTextInput.receiveAction(TextInputAction.done);
    await settle(tester);
    await tester.tap(find.byTooltip('Unread messages'));
    await settle(tester);
    await tester.tap(find.text('old'));
    await settle(tester);
    expect(find.byKey(const ValueKey('unread-target-old')), findsOneWidget);
    expect(unread.acknowledged, contains('old'));
    expect(search, findsNothing);
    await tester.pumpWidget(const SizedBox.shrink());
    unread.dispose();
    await tester.runAsync(() => bloc.close());
  });

  test(
      'groups only real parent relationships, leaving unrelated messages separate',
      () {
    threads.updateMessages(transport.room.map(Message.fromJson).toList());
    expect(threads.groups.map((g) => g.id), ['root', 'unrelated']);
    expect(threads.groups.first.original?.id, 'root');
    expect(threads.groups.first.replies.map((m) => m.id), ['reply-new']);
    expect(threads.groups.last.replies, isEmpty);
  });

  test(
      'fetches a missing original without hiding known replies on failure and allows retry',
      () async {
    transport.failParent = true;
    threads.updateMessages(
        [Message.fromJson(message('reply-new', 3, parent: 'root'))]);
    await threads.loadParent('root');
    expect(threads.groups.single.original, isNull);
    expect(threads.groups.single.replies.single.id, 'reply-new');
    expect(threads.thread('root').parentError, isNotNull);
    transport.failParent = false;
    await threads.loadParent('root');
    expect(threads.groups.single.original?.id, 'root');
  });

  test(
      'loads remote reply pages, deduplicates overlaps and orders replies oldest first',
      () async {
    threads.updateMessages(transport.room.map(Message.fromJson).toList());
    await threads.open('root');
    expect(threads.thread('root').nextLink, isNotNull);
    await threads.loadReplies('root', more: true);
    expect(threads.groups.first.replies.map((m) => m.id),
        ['reply-old', 'reply-new']);
    expect(threads.thread('root').nextLink, isNull);
  });

  test(
      'failed reply pagination preserves known replies and cursor then retries',
      () async {
    threads.updateMessages(transport.room.map(Message.fromJson).toList());
    await threads.open('root');
    transport.failReplies = true;
    await threads.loadReplies('root', more: true);
    expect(threads.groups.first.replies.single.id, 'reply-new');
    expect(threads.thread('root').error, isNotNull);
    expect(threads.thread('root').nextLink, isNotNull);
    transport.failReplies = false;
    await threads.loadReplies('root', more: true);
    expect(threads.groups.first.replies, hasLength(2));
    expect(threads.thread('root').error, isNull);
  });

  test('refresh keeps expanded threads and previously loaded older replies',
      () async {
    threads.updateMessages(transport.room.map(Message.fromJson).toList());
    await threads.open('root');
    await threads.loadReplies('root', more: true);
    await threads.loadReplies('root', refresh: true);
    expect(threads.thread('root').expanded, isTrue);
    expect(threads.thread('root').error, isNull);
    expect(threads.groups.first.replies.map((m) => m.id),
        ['reply-old', 'reply-new']);
    threads.updateMessages(transport.room.map(Message.fromJson).toList(),
        deletedIds: {'root'});
    expect(threads.groups.first.original, isNull);
    expect(threads.groups.first.replies.map((m) => m.id),
        ['reply-old', 'reply-new']);
  });

  test(
      'deletes a fetched reply outside room history through the normal bloc flow',
      () async {
    final bloc = MessagesBloc(webexApis: api);
    final loaded = bloc.stream.firstWhere((s) => s is MessagesLoaded);
    bloc.add(const LoadMessages('room', forceRefresh: true));
    await loaded;
    final deleted = bloc.stream.firstWhere((s) =>
        s is MessagesLoaded && s.deletedMessageIds.contains('reply-old'));
    bloc.add(DeleteMessage('reply-old',
        message: Message.fromJson(message('reply-old', 1, parent: 'root'))));
    await deleted.timeout(const Duration(seconds: 2));
    await bloc.close();
  });

  test('authoritative complete refresh removes remotely deleted cached replies',
      () async {
    threads.updateMessages(transport.room.map(Message.fromJson).toList());
    await threads.open('root');
    await threads.loadReplies('root', more: true);
    transport.firstReplies = [];
    transport.hasOlder = false;
    await threads.loadReplies('root', refresh: true);
    expect(threads.groups.first.replies, isEmpty);
    expect(threads.thread('root').nextLink, isNull);
  });

  test('an empty remote page with next Link is not treated as exhausted',
      () async {
    transport.firstReplies = [];
    threads.updateMessages(transport.room.map(Message.fromJson).toList());
    await threads.open('root');
    expect(threads.thread('root').nextLink, isNotNull);
    await threads.loadReplies('root', more: true);
    expect(threads.groups.first.replies, hasLength(2));
  });

  test('newer thread reply content wins over its stale room-page copy',
      () async {
    threads.updateMessages(transport.room.map(Message.fromJson).toList());
    transport.firstReplies = [
      {
        ...message('reply-new', 3, parent: 'root'),
        'text': 'edited reply',
        'updated': '2026-11-28T07:00:00Z'
      }
    ];
    await threads.open('root');
    expect(threads.groups.first.replies.single.text, 'edited reply');
  });

  test(
      'refresh re-fetches an off-page original and preserves it on transient failure',
      () async {
    threads.updateMessages(
        [Message.fromJson(message('reply-new', 3, parent: 'root'))]);
    await threads.loadParent('root');
    expect(threads.groups.single.original?.text, 'root');
    transport.parentText = 'edited original';
    final updated = Completer<void>();
    threads.addListener(() {
      if (!updated.isCompleted &&
          threads.groups.single.original?.text == 'edited original') {
        updated.complete();
      }
    });
    threads.refresh();
    await updated.future.timeout(const Duration(seconds: 1));
    transport.failParent = true;
    await threads.loadParent('root', refresh: true);
    expect(threads.groups.single.original?.text, 'edited original');
  });

  test('refresh during a pending original fetch queues one fresh fetch',
      () async {
    transport.gate = Completer<void>();
    transport.parentStarted = Completer<void>();
    threads.updateMessages(
        [Message.fromJson(message('reply-new', 3, parent: 'root'))]);
    final updated = Completer<void>();
    threads.addListener(() {
      if (!updated.isCompleted &&
          threads.groups.single.original?.text == 'edited while pending') {
        updated.complete();
      }
    });
    final first = threads.loadParent('root');
    await transport.parentStarted!.future;
    transport.parentText = 'edited while pending';
    threads.refresh();
    threads.refresh();
    transport.gate!.complete();
    await first;
    await updated.future.timeout(const Duration(seconds: 1));
    expect(transport.requests.where((r) => r.path == '/messages/root'),
        hasLength(2));
  });

  test('disposing a room ignores delayed original and reply results', () async {
    transport.gate = Completer<void>();
    threads.updateMessages(
        [Message.fromJson(message('reply-new', 3, parent: 'root'))]);
    final parent = threads.loadParent('root');
    final replies = threads.open('root');
    var notifications = 0;
    threads.addListener(() => notifications++);
    threads.dispose();
    final before = notifications;
    transport.gate!.complete();
    await Future.wait([parent, replies]);
    expect(notifications, before);
    // tearDown may dispose again; disposal is deliberately idempotent.
  });

  test('unknown roots cannot trigger reply requests', () async {
    threads.updateMessages([Message.fromJson(message('root', 0))]);
    await threads.open('root');
    await threads.loadReplies('root');
    await threads.loadParent('root');
    expect(transport.requests, isEmpty);
  });

  for (final removal in ['local deletion', 'authoritative empty refresh']) {
    test(
        'expanded thread can collapse after its last reply is removed by $removal',
        () async {
      transport.hasOlder = false;
      threads.updateMessages(transport.room.map(Message.fromJson).toList());
      await threads.open('root');
      if (removal == 'local deletion') {
        threads.updateMessages(transport.room.map(Message.fromJson).toList(),
            deletedIds: {'reply-new'});
      } else {
        transport.firstReplies = [];
        await threads.loadReplies('root', refresh: true);
      }
      expect(threads.thread('root').expanded, isTrue);
      expect(threads.hasThread('root'), isFalse);
      final requestsBeforeCollapse = transport.requests.length;
      await threads.open('root');
      expect(threads.thread('root').expanded, isFalse);
      expect(transport.requests, hasLength(requestsBeforeCollapse));
      await threads.open('root');
      expect(threads.thread('root').expanded, isFalse);
      expect(transport.requests, hasLength(requestsBeforeCollapse));
    });
  }

  test('successful pages and missing parent survive controller recreation',
      () async {
    final history = [Message.fromJson(message('reply-new', 3, parent: 'root'))];
    threads.updateMessages(history);
    await threads.loadParent('root');
    await threads.open('root');
    await threads.loadReplies('root', more: true);
    await threads.open('root');
    await threads.open('root');
    expect(transport.requests, hasLength(3));
    threads.dispose();
    threads = MessageThreads(api: api, roomId: 'room');
    threads.updateMessages(history);
    await threads.loadParent('root');
    await threads.open('root');
    expect(threads.groups.single.replies.map((m) => m.id),
        ['reply-old', 'reply-new']);
    expect(threads.thread('root').nextLink, isNull);
    expect(transport.requests, hasLength(3));
  });

  test('cache is isolated by API instance and account generation', () async {
    threads.updateMessages(transport.room.map(Message.fromJson).toList());
    await threads.open('root');
    final otherApi = WebexApis(
        customApiClient: DioApiClient(
            dio: Dio(BaseOptions(baseUrl: 'https://webexapis.com/v1'))
              ..httpClientAdapter = transport));
    final other = MessageThreads(api: otherApi, roomId: 'room');
    other.updateMessages(transport.room.map(Message.fromJson).toList());
    await other.open('root');
    other.dispose();
    currentAccountGeneration++;
    threads.dispose();
    threads = MessageThreads(api: api, roomId: 'room');
    threads.updateMessages(transport.room.map(Message.fromJson).toList());
    await threads.open('root');
    expect(
        transport.requests.where((r) => r.queryParameters['parentId'] != null),
        hasLength(3));
  });

  test('old account in-flight replies cannot populate the new session cache',
      () async {
    transport.gate = Completer<void>();
    threads.updateMessages(transport.room.map(Message.fromJson).toList());
    final pending = threads.open('root');
    currentAccountGeneration++;
    transport.gate!.complete();
    await pending;
    expect(threads.thread('root').replies, isEmpty);
    expect(threads.groups, isEmpty);
    expect(threads.hasThread('root'), isFalse);
    threads.dispose();
    threads = MessageThreads(api: api, roomId: 'room');
    threads.updateMessages(transport.room.map(Message.fromJson).toList());
    await threads.open('root');
    expect(
        transport.requests.where((r) => r.queryParameters['parentId'] != null),
        hasLength(2));
  });

  test('navigation to a shorter root-only history reuses all cached pages',
      () async {
    threads.updateMessages(transport.room.map(Message.fromJson).toList());
    await threads.open('root');
    await threads.loadReplies('root', more: true);
    threads.dispose();
    threads = MessageThreads(api: api, roomId: 'room');
    for (var i = 0; i < 3; i++) {
      threads.updateMessages([Message.fromJson(message('root', 0))]);
      threads.groups;
      await Future<void>.delayed(Duration.zero);
    }
    await threads.open('root');
    expect(transport.requests, hasLength(2));
    expect(threads.groups.single.replies, hasLength(2));
  });

  test('local reply deletion cannot resurrect through the session cache',
      () async {
    threads.updateMessages(transport.room.map(Message.fromJson).toList());
    await threads.open('root');
    await threads.loadReplies('root', more: true);
    threads.updateMessages(transport.room.map(Message.fromJson).toList(),
        deletedIds: {'reply-old'});
    threads.dispose();
    threads = MessageThreads(api: api, roomId: 'room');
    threads.updateMessages(transport.room.map(Message.fromJson).toList());
    expect(threads.groups.first.replies.map((m) => m.id), ['reply-new']);
  });

  test(
      'cached local tombstones also suppress stale room-page replies after navigation',
      () async {
    threads.updateMessages(transport.room.map(Message.fromJson).toList());
    await threads.open('root');
    threads.updateMessages(transport.room.map(Message.fromJson).toList(),
        deletedIds: {'reply-new'});
    threads.dispose();
    threads = MessageThreads(api: api, roomId: 'room');
    threads.updateMessages(transport.room.map(Message.fromJson).toList());
    expect(threads.groups.first.replies, isEmpty);
    expect(threads.hasThread('root'), isFalse);
  });

  test(
      'session cache evicts oldest thread entries instead of growing indefinitely',
      () async {
    transport.hasOlder = false;
    for (var i = 0; i < 81; i++) {
      threads.dispose();
      threads = MessageThreads(api: api, roomId: 'room');
      final reply = message('reply-$i', 1, parent: 'root-$i');
      transport.firstReplies = [reply];
      threads.updateMessages(
          [Message.fromJson(reply), Message.fromJson(message('root-$i', 0))]);
      await threads.open('root-$i');
    }
    threads.dispose();
    threads = MessageThreads(api: api, roomId: 'room');
    final firstReply = message('reply-0', 1, parent: 'root-0');
    transport.firstReplies = [firstReply];
    threads.updateMessages(
        [Message.fromJson(firstReply), Message.fromJson(message('root-0', 0))]);
    await threads.open('root-0');
    expect(transport.requests, hasLength(82));
  });

  test(
      '404 reply errors retain evidence and explicit retry works after recreation',
      () async {
    threads.updateMessages(transport.room.map(Message.fromJson).toList());
    transport.failReplies = true;
    transport.replyFailureStatus = 404;
    transport.replyBody = {
      'message': 'message not found',
      'errors': [
        {'description': 'message not found'}
      ],
      'trackingId': 'server-tracking-id'
    };
    await threads.open('root');
    expect(threads.thread('root').loaded, isFalse);
    expect(threads.thread('root').error,
        'Webex could not find this thread. Retry or refresh the space.');
    expect(threads.groups.first.replies.single.id, 'reply-new');
    threads.dispose();
    threads = MessageThreads(api: api, roomId: 'room');
    threads.updateMessages(transport.room.map(Message.fromJson).toList());
    await threads.open('root');
    expect(transport.requests, hasLength(1));
    expect(threads.thread('root').error,
        'Webex could not find this thread. Retry or refresh the space.');
    transport.failReplies = false;
    transport.replyBody = null;
    await threads.loadReplies('root');
    expect(threads.thread('root').loaded, isTrue);
    expect(threads.thread('root').error, isNull);
    expect(transport.requests, hasLength(2));
  });

  for (final status in [401, 403]) {
    test('HTTP $status reply failure explains access denial safely', () async {
      threads.updateMessages(transport.room.map(Message.fromJson).toList());
      transport.failReplies = true;
      transport.replyFailureStatus = status;
      await threads.open('root');
      expect(threads.thread('root').loaded, isFalse);
      expect(threads.thread('root').error,
          'Webex denied access to this thread. Check your sign-in and space access.');
      expect(threads.groups.first.replies.single.id, 'reply-new');
    });
  }

  test('server reply failures retain the generic retry message', () async {
    threads.updateMessages(transport.room.map(Message.fromJson).toList());
    transport.failReplies = true;
    await threads.open('root');
    expect(threads.thread('root').loaded, isFalse);
    expect(threads.thread('root').error,
        'Replies could not be loaded. Try again.');
    expect(threads.groups.first.replies.single.id, 'reply-new');
  });

  for (final body in [
    {'message': 'private server body'},
    {
      'items': [
        {'id': 'wrong', 'roomId': 'other', 'parentId': 'root'}
      ]
    },
  ]) {
    test(
        'invalid thread response is distinguished without exposing its body $body',
        () async {
      threads.updateMessages(transport.room.map(Message.fromJson).toList());
      transport.replyBody = body;
      await threads.open('root');
      expect(threads.thread('root').loaded, isFalse);
      expect(threads.thread('root').error,
          'Webex returned an invalid reply response. Try again.');
      expect(threads.groups.first.replies.single.id, 'reply-new');
    });
  }

  test('network exceptions never expose URLs, credentials or raw errors',
      () async {
    threads.updateMessages(transport.room.map(Message.fromJson).toList());
    transport.replyTransportError =
        'https://private.example/messages?token=secret Authorization: Bearer secret';
    await threads.open('root');
    expect(threads.thread('root').loaded, isFalse);
    expect(threads.thread('root').error,
        'Replies could not be loaded. Try again.');
    expect(threads.groups.first.replies.single.id, 'reply-new');
  });

  test('manual refresh invalidates collapsed cached replies for next open',
      () async {
    threads.updateMessages(transport.room.map(Message.fromJson).toList());
    await threads.open('root');
    await threads.open('root');
    threads.refresh();
    await threads.open('root');
    await Future<void>.delayed(Duration.zero);
    expect(
        transport.requests.where((r) => r.queryParameters['parentId'] != null),
        hasLength(2));
  });

  test('new reply evidence after navigation is visible and refreshed lazily',
      () async {
    transport.hasOlder = false;
    threads.updateMessages(transport.room.map(Message.fromJson).toList());
    await threads.open('root');
    threads.dispose();
    threads = MessageThreads(api: api, roomId: 'room');
    transport.room = [
      message('reply-fresh', 4, parent: 'root'),
      ...transport.room
    ];
    transport.firstReplies = [
      message('reply-fresh', 4, parent: 'root'),
      message('reply-new', 3, parent: 'root')
    ];
    threads.updateMessages(transport.room.map(Message.fromJson).toList());
    expect(
        threads.groups.first.replies.map((m) => m.id), contains('reply-fresh'));
    expect(transport.requests, hasLength(1));
    await threads.open('root');
    expect(transport.requests, hasLength(2));
  });

  test('changed evidence in a collapsed known thread waits until it opens',
      () async {
    threads.updateMessages(transport.room.map(Message.fromJson).toList());
    await threads.open('root');
    await threads.open('root');
    threads.updateMessages([
      Message.fromJson(message('reply-fresh', 4, parent: 'root')),
      ...transport.room.map(Message.fromJson)
    ]);
    await Future<void>.delayed(const Duration(milliseconds: 30));
    expect(transport.requests, hasLength(1));
    await threads.open('root');
    expect(transport.requests, hasLength(2));
  });

  test('newer room-history reply survives navigation and stale revalidation',
      () async {
    transport.hasOlder = false;
    threads.updateMessages(transport.room.map(Message.fromJson).toList());
    await threads.open('root');
    await threads.open('root');
    final edited = Message.fromJson({
      ...message('reply-new', 3, parent: 'root'),
      'text': 'edited reply',
      'updated': '2026-11-28T08:00:00Z'
    });
    threads.updateMessages([edited, Message.fromJson(message('root', 0))]);
    expect(threads.groups.single.replies.single.text, 'edited reply');
    threads.dispose();
    threads = MessageThreads(api: api, roomId: 'room');
    threads.updateMessages([Message.fromJson(message('root', 0))]);
    expect(threads.groups.single.replies.single.text, 'edited reply');
    transport.gate = Completer<void>();
    final pending = threads.open('root');
    expect(threads.groups.single.replies.single.text, 'edited reply');
    transport.gate!.complete();
    await pending;
    expect(threads.groups.single.replies.single.text, 'edited reply');
    expect(transport.requests, hasLength(2));
  });

  test('newer room-history parent survives navigation and stale fetches',
      () async {
    final reply = Message.fromJson(message('reply-new', 3, parent: 'root'));
    threads.updateMessages([reply]);
    await threads.loadParent('root');
    threads.updateMessages([
      reply,
      Message.fromJson({
        ...message('root', 0),
        'text': 'edited original',
        'updated': '2026-11-28T08:00:00Z'
      })
    ]);
    threads.dispose();
    threads = MessageThreads(api: api, roomId: 'room');
    threads.updateMessages([reply]);
    expect(threads.groups.single.original?.text, 'edited original');
    await threads.loadParent('root');
    expect(transport.requests, hasLength(1));
    await threads.loadParent('root', refresh: true);
    expect(threads.groups.single.original?.text, 'edited original');
    expect(transport.requests, hasLength(2));
  });

  test('in-flight reply snapshot cannot overwrite a newer room-history edit',
      () async {
    transport.hasOlder = false;
    threads.updateMessages(transport.room.map(Message.fromJson).toList());
    transport.gate = Completer<void>();
    final pending = threads.open('root');
    threads.updateMessages([
      Message.fromJson({
        ...message('reply-new', 3, parent: 'root'),
        'text': 'edited during request',
        'updated': '2026-11-28T08:00:00Z'
      }),
      Message.fromJson(message('root', 0))
    ]);
    transport.gate!.complete();
    await pending;
    threads.dispose();
    threads = MessageThreads(api: api, roomId: 'room');
    threads.updateMessages([Message.fromJson(message('root', 0))]);
    expect(threads.groups.single.replies.single.text, 'edited during request');
  });

  test(
      'new history during initial fetch queues one targeted followup without losing replies',
      () async {
    transport.hasOlder = false;
    threads.updateMessages(transport.room.map(Message.fromJson).toList());
    transport.gate = Completer<void>();
    transport.repliesStarted = Completer<void>();
    final pending = threads.open('root');
    await transport.repliesStarted!.future;
    threads.updateMessages([
      Message.fromJson(message('reply-fresh', 4, parent: 'root')),
      ...transport.room.map(Message.fromJson)
    ]);
    transport.firstReplies = [
      message('reply-fresh', 4, parent: 'root'),
      message('reply-new', 3, parent: 'root')
    ];
    final followedUp = Completer<void>();
    threads.addListener(() {
      if (!followedUp.isCompleted &&
          transport.requests.length == 2 &&
          !threads.thread('root').loading) {
        followedUp.complete();
      }
    });
    transport.gate!.complete();
    await pending;
    await followedUp.future.timeout(const Duration(seconds: 1));
    await Future<void>.delayed(const Duration(milliseconds: 30));
    expect(
        threads.groups.first.replies.map((m) => m.id), contains('reply-fresh'));
    threads.dispose();
    threads = MessageThreads(api: api, roomId: 'room');
    threads.updateMessages([Message.fromJson(message('root', 0))]);
    expect(threads.groups.single.replies.map((m) => m.id),
        contains('reply-fresh'));
    expect(transport.requests, hasLength(2));
  });

  test(
      'old pagination chain cannot delete replies learned after its first page',
      () async {
    threads.updateMessages(transport.room.map(Message.fromJson).toList());
    await threads.open('root');
    await threads.open('root');
    threads.updateMessages([
      Message.fromJson(message('reply-fresh', 4, parent: 'root')),
      ...transport.room.map(Message.fromJson)
    ]);
    await threads.loadReplies('root', more: true);
    expect(
        threads.groups.first.replies.map((m) => m.id), contains('reply-fresh'));
    expect(threads.thread('root').needsRefresh, isTrue);
    expect(transport.requests, hasLength(2));
  });

  testWidgets('unchanged Mercury room refresh does not reload cached threads',
      (tester) async {
    final bloc = MessagesBloc(webexApis: api);
    await showRoom(tester, bloc);
    await tester.tap(find.text('View replies').first);
    await settle(tester);
    final before = transport.requests
        .where((r) => r.queryParameters['parentId'] != null)
        .length;
    for (var i = 0; i < 3; i++) {
      mercury.add({
        'data': {
          'eventType': 'conversation.activity',
          'activity': {
            'target': {'id': 'room'}
          }
        }
      });
      await settle(tester);
    }
    expect(
        transport.requests.where((r) => r.queryParameters['parentId'] != null),
        hasLength(before));
    expect(find.text('View replies'), findsNothing);
    await tester.pumpWidget(const SizedBox.shrink());
    await tester.runAsync(() => bloc.close());
  });

  testWidgets('standalone parent offers Reply and selects its own thread',
      (tester) async {
    transport.room = [message('root', 0)];
    final bloc = MessagesBloc(webexApis: api);
    try {
      await showRoom(tester, bloc);
      final reply = find.byKey(const ValueKey('reply-to-root'));
      expect(reply, findsOneWidget);
      expect(find.descendant(of: reply, matching: find.text('Reply')),
          findsOneWidget);
      expect(find.text('View replies'), findsNothing);
      expectMetadataAction(tester, reply, 'root');
      await tester.tap(reply);
      await tester.pump();
      expect(
          tester.widget<MessageComposer>(find.byType(MessageComposer)).parentId,
          'root');
      expect(find.text('Replying in thread'), findsOneWidget);
    } finally {
      await tester.pumpWidget(const SizedBox.shrink());
      await tester.runAsync(() => bloc.close());
    }
  });

  testWidgets(
      'expanded thread has one trailing Reply targeting the original parent',
      (tester) async {
    transport.room = [
      message('reply-new', 3, parent: 'root'),
      message('reply-old', 1, parent: 'root'),
      message('root', 0),
    ];
    transport.firstReplies = transport.room.take(2).toList();
    transport.hasOlder = false;
    final bloc = MessagesBloc(webexApis: api);
    try {
      await showRoom(tester, bloc);
      final group = find.byKey(const ValueKey('message-thread-root'));
      final replyActions = find.descendant(
          of: group,
          matching: find.byWidgetPredicate((widget) =>
              widget is TextButton &&
              widget.key is ValueKey<String> &&
              (widget.key! as ValueKey<String>).value.startsWith('reply-to-')));
      expect(replyActions, findsNothing,
          reason: 'A collapsed parent with replies only offers View replies.');
      await tester.tap(find.text('View replies'));
      await settle(tester);
      expect(replyActions, findsOneWidget);
      expect(find.byKey(const ValueKey('reply-to-reply-new')), findsNothing);
      expect(find.byKey(const ValueKey('reply-to-reply-old')), findsNothing);
      final reply = find.byKey(const ValueKey('reply-to-root'));
      expect(find.descendant(of: reply, matching: find.text('Reply')),
          findsOneWidget);
      expectMetadataAction(tester, reply, 'reply-new');
      expect(
          tester.getTopLeft(reply).dy,
          greaterThanOrEqualTo(
              tester.getBottomLeft(find.text('reply-new')).dy));
      await tester.tap(reply);
      await tester.pump();
      expect(
          tester.widget<MessageComposer>(find.byType(MessageComposer)).parentId,
          'root');
      await tester.tap(find.text('Hide replies'));
      await settle(tester);
      expect(replyActions, findsNothing);
      expect(
          tester.widget<MessageComposer>(find.byType(MessageComposer)).parentId,
          isNull);
    } finally {
      await tester.pumpWidget(const SizedBox.shrink());
      await tester.runAsync(() => bloc.close());
    }
  });

  testWidgets(
      'inline expansion uses real replies without a fabricated total count',
      (tester) async {
    final bloc = MessagesBloc(webexApis: api);
    await showRoom(tester, bloc);
    expect(find.text('root'), findsOneWidget);
    expect(find.text('unrelated'), findsOneWidget);
    expect(find.text('reply-new'), findsNothing);
    await tester.tap(find.descendant(
        of: find.byKey(const ValueKey('message-thread-root')),
        matching: find.text('View replies')));
    await settle(tester);
    expect(find.text('reply-new'), findsOneWidget);
    await tester.tap(find.text('Load older replies'));
    await settle(tester);
    expect(find.text('reply-old'), findsOneWidget);
    expect(tester.getTopLeft(find.text('root')).dy,
        lessThan(tester.getTopLeft(find.text('reply-old')).dy));
    expect(tester.getTopLeft(find.text('reply-old')).dy,
        lessThan(tester.getTopLeft(find.text('reply-new')).dy));
    expect(find.textContaining('2 replies'), findsNothing);
    await tester.pumpWidget(const SizedBox.shrink());
    await tester.runAsync(() => bloc.close());
  });

  for (final width in [320.0, 1200.0]) {
    for (final outgoing in [false, true]) {
      testWidgets(
          'reply actions share ${outgoing ? 'outgoing' : 'incoming'} timestamps at ${width.toInt()}px',
          (tester) async {
        tester.view.physicalSize = Size(width, 900);
        tester.view.devicePixelRatio = 1;
        addTearDown(tester.view.resetPhysicalSize);
        addTearDown(tester.view.resetDevicePixelRatio);
        final parent = {
          ...message('root', 0),
          'personId': outgoing ? 'thread-account' : 'other-account',
          'text': 'Parent message',
        };
        final reply = {
          ...message('reply-new', 3, parent: 'root'),
          // The toggle follows its parent, not the author of the reply.
          'personId': outgoing ? 'other-account' : 'thread-account',
        };
        transport.room = [reply, parent];
        transport.firstReplies = [reply];
        transport.hasOlder = false;
        final bloc = MessagesBloc(webexApis: api);
        try {
          await showRoom(tester, bloc);
          final parentRow = find
              .byKey(ValueKey('${outgoing ? 'own' : 'incoming'}-message-root'));
          expect(parentRow, findsOneWidget);
          final parentBubble = find.descendant(
              of: parentRow,
              matching: find.byWidgetPredicate((widget) =>
                  widget is Container && widget.decoration is BoxDecoration));
          expect(parentBubble, findsOneWidget);

          void expectToggleGeometry(String label) {
            final toggle = find.ancestor(
                of: find.text(label),
                matching:
                    find.byWidgetPredicate((widget) => widget is TextButton));
            expectMetadataAction(tester, toggle, 'root');
          }

          expectToggleGeometry('View replies');
          await tester.tap(find.text('View replies'));
          await settle(tester);
          expectToggleGeometry('Hide replies');
          expect(find.text('reply-new'), findsOneWidget);
          final footer = find.byKey(const ValueKey('reply-to-root'));
          expect(footer, findsOneWidget);
          expect(
              find.byKey(const ValueKey('reply-to-reply-new')), findsNothing);
          expectMetadataAction(tester, footer, 'reply-new');
          expect(
              tester.getRect(footer).top,
              greaterThanOrEqualTo(
                  tester.getBottomLeft(find.text('reply-new')).dy));
          final replyRequests = transport.requests
              .where((request) => request.queryParameters['parentId'] == 'root')
              .length;
          await tester.tap(find.text('Hide replies'));
          await settle(tester);
          expectToggleGeometry('View replies');
          expect(find.text('reply-new'), findsNothing);
          await tester.tap(find.text('View replies'));
          await settle(tester);
          expectToggleGeometry('Hide replies');
          expect(
              transport.requests.where(
                  (request) => request.queryParameters['parentId'] == 'root'),
              hasLength(replyRequests),
              reason: 'Alignment must not change cached reply expansion.');
          expect(tester.takeException(), isNull);
        } finally {
          await tester.pumpWidget(const SizedBox.shrink());
          await tester.runAsync(() => bloc.close());
        }
      });
    }
  }

  testWidgets(
      'ordinary roots never offer speculative replies or parent lookups',
      (tester) async {
    transport.room = [message('root', 0)];
    final bloc = MessagesBloc(webexApis: api);
    await showRoom(tester, bloc);
    expect(find.text('View replies'), findsNothing);
    mercury.add({
      'data': {
        'eventType': 'conversation.activity',
        'activity': {
          'target': {'id': 'room'}
        }
      }
    });
    await settle(tester);
    await showRoom(tester, bloc);
    expect(
        transport.requests.where((r) =>
            r.queryParameters['parentId'] != null ||
            r.path == '/messages/root'),
        isEmpty);
    await tester.pumpWidget(const SizedBox.shrink());
    await tester.runAsync(() => bloc.close());
  });

  testWidgets(
      'unavailable original still allows inline known replies and retry',
      (tester) async {
    transport.room = [message('reply-new', 3, parent: 'root')];
    transport.failParent = true;
    final bloc = MessagesBloc(webexApis: api);
    await showRoom(tester, bloc);
    expect(find.text('Original message unavailable'), findsOneWidget);
    await tester.tap(find.text('View replies'));
    await settle(tester);
    expect(find.text('reply-new'), findsOneWidget);
    final reply = find.byKey(const ValueKey('reply-to-root'));
    expect(reply, findsOneWidget);
    expect(find.byKey(const ValueKey('reply-to-reply-new')), findsNothing);
    await tester.tap(reply);
    await tester.pump();
    expect(
        tester.widget<MessageComposer>(find.byType(MessageComposer)).parentId,
        'root');
    transport.failParent = false;
    await tester.tap(find.text('Retry original'));
    await settle(tester);
    expect(find.text('root'), findsOneWidget);
    await tester.pumpWidget(const SizedBox.shrink());
    await tester.runAsync(() => bloc.close());
  });

  testWidgets('Mercury refreshes an expanded thread without closing it',
      (tester) async {
    final bloc = MessagesBloc(webexApis: api);
    await showRoom(tester, bloc);
    await tester.tap(find.descendant(
        of: find.byKey(const ValueKey('message-thread-root')),
        matching: find.text('View replies')));
    await settle(tester);
    final before = transport.requests
        .where((r) => r.queryParameters['parentId'] == 'root')
        .length;
    transport.room = [
      message('reply-fresh', 4, parent: 'root'),
      ...transport.room
    ];
    transport.firstReplies = [
      message('reply-fresh', 4, parent: 'root'),
      message('reply-new', 3, parent: 'root')
    ];
    mercury.add({
      'data': {
        'eventType': 'conversation.activity',
        'activity': {
          'target': {'id': 'room'}
        }
      }
    });
    await settle(tester);
    expect(
        transport.requests
            .where((r) => r.queryParameters['parentId'] == 'root')
            .length,
        greaterThan(before));
    expect(find.text('Hide replies'), findsOneWidget);
    expect(find.text('reply-fresh'), findsOneWidget);
    expect(
        (bloc.state as MessagesLoaded).messages.any((m) => m.id == 'unrelated'),
        isTrue);
    await tester.pumpWidget(const SizedBox.shrink());
    await tester.runAsync(() => bloc.close());
  });

  testWidgets('late fetched original cannot enter a newly selected room',
      (tester) async {
    transport.room = [message('reply-new', 3, parent: 'root')];
    transport.gate = Completer<void>();
    final bloc = MessagesBloc(webexApis: api);
    await showRoom(tester, bloc);
    expect(find.text('Original message unavailable'), findsOneWidget);
    transport.room = [message('second-root', 0, room: 'second')];
    await showRoom(tester, bloc, room: 'second');
    transport.gate!.complete();
    await settle(tester);
    expect(find.text('second-root'), findsOneWidget);
    expect(find.text('root'), findsNothing);
    expect(find.text('reply-new'), findsNothing);
    await tester.pumpWidget(const SizedBox.shrink());
    await tester.runAsync(() => bloc.close());
  });
}
