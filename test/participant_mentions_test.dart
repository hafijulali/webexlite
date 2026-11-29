import 'dart:async';

import 'package:dio/dio.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:packer/network/apiclient.dart';
import 'package:provider/provider.dart';
import 'package:webexapis/webexapis.dart';
import 'package:webexlite/init.dart' as app;
import 'package:webexlite/screens/messages_page/widgets/message_composer.dart';
import 'package:webexlite/screens/messages_page/widgets/message_body.dart';
import 'package:webexlite/screens/messages_page/mention_draft.dart';
import 'package:webexlite/core/services/room_participants.dart';

const _aliceId = 'Y2lzY29zcGFyazovL3VzL1BFT1BMRS9hbGljZQ';
const _secondId = 'Y2lzY29zcGFyazovL3VzL1BFT1BMRS9zZWNvbmQ';

class _MembersClient implements DioApiClient {
  @override
  final options = BaseOptions(baseUrl: 'https://webexapis.com/v1');
  final requests = <({String path, Map<String, dynamic> query})>[];
  List<Map<String, dynamic>> members = [
    {
      'personId': _aliceId,
      'personDisplayName': 'Alice Cooper',
      'personEmail': 'alice@example.com',
    },
    {
      'personId': _secondId,
      'personDisplayName': 'Bob Baker',
      'personEmail': 'bob@example.com',
    },
  ];
  Future<Response<dynamic>> Function(Map<String, dynamic>)? response;
  bool fail = false;

  Response<dynamic> page(Map<String, dynamic> query,
          {List<Map<String, dynamic>>? items, String? next}) =>
      Response<dynamic>(
        requestOptions: RequestOptions(path: '/memberships'),
        statusCode: 200,
        headers: Headers.fromMap({
          if (next != null) 'link': ['<$next>; rel="next"']
        }),
        data: {
          'items': [
            for (final member in items ?? members)
              {'roomId': query['roomId'], ...member},
          ]
        },
      );

  @override
  Future<Response<dynamic>> get(String url,
      {Map<String, String>? headers,
      Object? data,
      Map<String, dynamic>? queryParams,
      Options? options}) async {
    final query = Map<String, dynamic>.from(queryParams ?? {});
    requests.add((path: url, query: query));
    if (fail) throw StateError('Private transport diagnostic must not appear');
    return response == null ? page(query) : await response!(query);
  }

  @override
  dynamic noSuchMethod(Invocation invocation) =>
      throw UnsupportedError('${invocation.memberName}');
}

class _MentionApi implements WebexApis {
  @override
  final _MembersClient apiClient = _MembersClient();
  final sent = <Map<String, dynamic>>[];
  bool failSend = false;

  @override
  Future<Map<String, dynamic>> postMessage(Map<String, dynamic> message) async {
    sent.add(Map<String, dynamic>.from(message));
    if (failSend) throw StateError('temporary send failure');
    return {'id': 'confirmed'};
  }

  @override
  dynamic noSuchMethod(Invocation invocation) =>
      throw UnsupportedError('${invocation.memberName}');
}

Finder get _draft => find.byKey(const ValueKey('message-draft'));
TextEditingController _controller(WidgetTester tester) =>
    tester.widget<TextField>(_draft).controller!;

Future<void> _show(WidgetTester tester, _MentionApi api,
    {String room = 'room-a'}) async {
  await tester.pumpWidget(Provider<WebexApis>.value(
    value: api,
    child: MaterialApp(
      home: Scaffold(
        body: Column(children: [
          const Expanded(child: SizedBox()),
          MessageComposer(roomId: room, roomTitle: 'Test space'),
        ]),
      ),
    ),
  ));
  await tester.pump();
}

Future<void> _type(WidgetTester tester, String text) async {
  await tester.enterText(_draft, text);
  await tester.pump(const Duration(milliseconds: 250));
  await tester.pump();
}

Future<void> _pick(WidgetTester tester, {String id = _aliceId}) async {
  await tester.tap(find.byKey(ValueKey('mention-person-$id')));
  await tester.pump();
}

Future<void> _send(WidgetTester tester) async {
  await tester.tap(find.byTooltip('Send message'));
  await tester.pump();
}

void main() {
  late int generation;
  setUp(() => generation = app.currentAccountGeneration);
  tearDown(() => app.currentAccountGeneration = generation);

  for (final enabled in [true, false]) {
    testWidgets(
        'received mention tokens render readable names with Markdown $enabled',
        (tester) async {
      await tester.pumpWidget(MaterialApp(
          home: Scaffold(
              body: MessageBody(
        markdown: 'Hello <@personId:$_aliceId|Alice Cooper> and '
            '<@personEmail:bob@example.com|Bob Baker>',
        enabled: enabled,
        style: const TextStyle(fontSize: 14, color: Colors.black),
      ))));
      await tester.pump();
      final rendered = tester
          .widgetList<RichText>(find.byType(RichText))
          .map((widget) => widget.text.toPlainText())
          .join('\n');
      expect(rendered, contains('@Alice Cooper'));
      expect(rendered, contains('@Bob Baker'));
      expect(rendered, isNot(contains(_aliceId)));
      expect(rendered, isNot(contains('personEmail:')));
      expect(
          MessageBody.plainText(markdown: '<@personId:$_aliceId|Alice Cooper>'),
          '@Alice Cooper');
    });
  }

  testWidgets('mention-looking tokens in fenced and inline code stay literal',
      (tester) async {
    const token = '<@personId:$_aliceId|Literal>';
    await tester.pumpWidget(const MaterialApp(
        home: Scaffold(
            body: MessageBody(
      markdown: '`$token`\n\n```text\n$token\n```',
      enabled: true,
      style: TextStyle(fontSize: 14, color: Colors.black),
    ))));
    await tester.pump();
    final rendered = tester
        .widgetList<RichText>(find.byType(RichText))
        .map((widget) => widget.text.toPlainText())
        .join('\n');
    expect(RegExp(RegExp.escape(token)).allMatches(rendered), hasLength(2));
  });

  testWidgets('mention-looking tokens in four-space indented code stay literal',
      (tester) async {
    const token = '<@personId:$_aliceId|Literal>';
    await tester.pumpWidget(const MaterialApp(
        home: Scaffold(
            body: MessageBody(
      markdown:
          'Example:\n\n    $token\n \t$token\n  \t$token\n   \t$token\n    second line',
      enabled: true,
      style: TextStyle(fontSize: 14, color: Colors.black),
    ))));
    await tester.pump();
    final rendered = tester
        .widgetList<RichText>(find.byType(RichText))
        .map((widget) => widget.text.toPlainText())
        .join('\n');
    expect(rendered, contains(token));
    expect(RegExp(RegExp.escape(token)).allMatches(rendered), hasLength(4));
    expect(rendered, isNot(contains('**@Literal**')));
  });

  testWidgets(
      'plain drafts and email addresses never trigger participant lookup',
      (tester) async {
    final api = _MentionApi();
    await _show(tester, api);
    await _type(tester, 'Email alice@example.com or write *literal* text.');
    expect(api.apiClient.requests, isEmpty);
    await _send(tester);
    expect(api.sent.single, {
      'roomId': 'room-a',
      'text': 'Email alice@example.com or write *literal* text.',
    });
  });

  testWidgets(
      'touch selection inserts a readable name and sends canonical markdown',
      (tester) async {
    final api = _MentionApi();
    await _show(tester, api);
    await _type(tester, 'Hello @ali');
    expect(api.apiClient.requests.single.path, '/memberships');
    expect(
        api.apiClient.requests.single.query, {'roomId': 'room-a', 'max': 100});
    expect(find.text('Alice Cooper'), findsOneWidget);
    expect(find.text('alice@example.com'), findsOneWidget);
    expect(find.text('Bob Baker'), findsNothing);
    await _pick(tester);
    expect(_controller(tester).text, 'Hello @Alice Cooper ');
    expect(_controller(tester).selection.baseOffset,
        _controller(tester).text.length);
    await _send(tester);
    expect(api.sent.single, {
      'roomId': 'room-a',
      'text': 'Hello @Alice Cooper ',
      'markdown': 'Hello <@personId:$_aliceId|Alice Cooper> ',
    });
    expect(_controller(tester).text, isEmpty);
  });

  testWidgets('keyboard Enter selects suggestion before it can send the draft',
      (tester) async {
    final api = _MentionApi();
    await _show(tester, api);
    await _type(tester, '@alice@example');
    await tester.sendKeyEvent(LogicalKeyboardKey.arrowDown);
    await tester.sendKeyEvent(LogicalKeyboardKey.enter);
    await tester.pump();
    expect(api.sent, isEmpty);
    expect(_controller(tester).text, '@Alice Cooper ');
    await tester.sendKeyEvent(LogicalKeyboardKey.enter);
    await tester.pump();
    expect(api.sent.single['markdown'], '<@personId:$_aliceId|Alice Cooper> ');
  });

  testWidgets(
      'real arrow keys choose distinct people and Escape dismisses without sending',
      (tester) async {
    final api = _MentionApi();
    await _show(tester, api);
    await _type(tester, '@');
    ListTile tile(String id) =>
        tester.widget<ListTile>(find.byKey(ValueKey('mention-person-$id')));
    expect(tile(_aliceId).selected, isTrue);
    await tester.sendKeyEvent(LogicalKeyboardKey.arrowDown);
    await tester.pump();
    expect(tile(_secondId).selected, isTrue);
    await tester.sendKeyEvent(LogicalKeyboardKey.arrowUp);
    await tester.pump();
    expect(tile(_aliceId).selected, isTrue);
    await tester.sendKeyEvent(LogicalKeyboardKey.escape);
    await tester.pump();
    expect(find.byKey(const ValueKey('participant-picker')), findsNothing);
    expect(_controller(tester).text, '@');
    expect(api.sent, isEmpty);
    await _type(tester, '@');
    _controller(tester).value = const TextEditingValue(
        text: '@b', selection: TextSelection.collapsed(offset: 2));
    await tester.pump();
    await tester.sendKeyEvent(LogicalKeyboardKey.enter);
    await tester.pump();
    expect(_controller(tester).text, '@Bob Baker ');
    expect(api.sent, isEmpty);
  });

  test(
      'mention serializer keeps an explicit reply parentId and raw plain fallback',
      () {
    final controller = MentionDraftController();
    controller.value = const TextEditingValue(
        text: '@ali', selection: TextSelection.collapsed(offset: 4));
    controller.choose(const RoomParticipant(
        personId: _aliceId, name: 'Alice Cooper', email: 'alice@example.com'));
    expect(controller.message(roomId: 'room-a', parentId: 'thread-root'), {
      'roomId': 'room-a',
      'parentId': 'thread-root',
      'text': '@Alice Cooper ',
      'markdown': '<@personId:$_aliceId|Alice Cooper> ',
    });
    controller.dispose();
  });

  for (final removeFirst in [true, false]) {
    testWidgets(
        'two selected mentions keep IDs and order when first is ${removeFirst ? 'deleted' : 'edited'}',
        (tester) async {
      final api = _MentionApi()..failSend = true;
      await _show(tester, api);
      await _type(tester, '@ali');
      await _pick(tester);
      await _type(tester, '${_controller(tester).text}@bob');
      await _pick(tester, id: _secondId);
      await _send(tester);
      expect(api.sent.single['markdown'],
          '<@personId:$_aliceId|Alice Cooper> <@personId:$_secondId|Bob Baker> ');
      final text = _controller(tester).text;
      _controller(tester).value = TextEditingValue(
          text: removeFirst
              ? text.replaceFirst('@Alice Cooper ', '')
              : text.replaceFirst('Alice Cooper', 'Alice Xooper'),
          selection: const TextSelection.collapsed(offset: 0));
      await tester.pump();
      api.failSend = false;
      await _send(tester);
      final markdown = api.sent.last['markdown'] as String;
      expect(markdown, isNot(contains(_aliceId)));
      expect(markdown, contains('<@personId:$_secondId|Bob Baker>'));
      expect(RegExp(r'<@personId:').allMatches(markdown), hasLength(1));
    });
  }

  testWidgets(
      'multiword query and duplicate names retain selected person identity',
      (tester) async {
    final api = _MentionApi();
    api.apiClient.members[1] = {
      'personId': _secondId,
      'personDisplayName': 'Alice Cooper',
      'personEmail': 'other-alice@example.com',
    };
    await _show(tester, api);
    await _type(tester, 'Ask @Alice Coo');
    expect(find.text('Alice Cooper'), findsNWidgets(2));
    await _pick(tester, id: _secondId);
    await _send(tester);
    expect(api.sent.single['markdown'],
        'Ask <@personId:$_secondId|Alice Cooper> ');
  });

  testWidgets(
      'cursor replacement and edits before mention preserve its identity',
      (tester) async {
    final api = _MentionApi();
    await _show(tester, api);
    await _type(tester, 'Hi @ali tail');
    _controller(tester).selection = const TextSelection.collapsed(offset: 7);
    await tester.pump();
    await _pick(tester);
    expect(_controller(tester).text, 'Hi @Alice Cooper  tail');
    final current = _controller(tester).text;
    _controller(tester).value = TextEditingValue(
        text: 'Well, $current',
        selection: const TextSelection.collapsed(offset: 6));
    await tester.pump();
    await _send(tester);
    expect(api.sent.single['markdown'],
        'Well, Hi <@personId:$_aliceId|Alice Cooper>  tail');
  });

  testWidgets(
      'editing or removing a selected name removes its mention metadata',
      (tester) async {
    final api = _MentionApi();
    await _show(tester, api);
    await _type(tester, '@ali');
    await _pick(tester);
    await _type(tester, '@Alice Xooper ');
    await _send(tester);
    expect(api.sent.single, {'roomId': 'room-a', 'text': '@Alice Xooper '});
    await _type(tester, '@ali');
    await _pick(tester);
    await _type(tester, 'No names remain');
    await _send(tester);
    expect(api.sent.last, {'roomId': 'room-a', 'text': 'No names remain'});
  });

  testWidgets(
      'only selected spans become mentions and surrounding markdown is escaped',
      (tester) async {
    final api = _MentionApi();
    await _show(tester, api);
    const prefix = '*literal* [link](x) <@all> email@example.com ';
    await _type(tester, '$prefix@ali');
    await _pick(tester);
    await _send(tester);
    expect(api.sent.single['text'], '$prefix@Alice Cooper ');
    final markdown = api.sent.single['markdown'] as String;
    expect(markdown, contains(r'\*literal\*'));
    expect(markdown, contains(r'\[link\]\(x\)'));
    expect(markdown, isNot(contains('<@all>')));
    expect(markdown, contains('<@personId:$_aliceId|Alice Cooper>'));
    expect(RegExp(r'<@personId:').allMatches(markdown), hasLength(1));
  });

  testWidgets('member display names cannot inject mention delimiters',
      (tester) async {
    final api = _MentionApi();
    const name = 'Alice <@all> | **Admin**';
    api.apiClient.members[0]['personDisplayName'] = name;
    await _show(tester, api);
    await _type(tester, '@ali');
    await _pick(tester);
    expect(_controller(tester).text, '@$name ');
    await _send(tester);
    final markdown = api.sent.single['markdown'] as String;
    expect(markdown, isNot(contains('<@all>')));
    expect(RegExp(r'<@personId:').allMatches(markdown), hasLength(1));
    expect(RegExp(r'\|').allMatches(markdown), hasLength(1));
    expect(RegExp('>').allMatches(markdown), hasLength(1));
  });

  testWidgets('lookup follows room-scoped Link pages including empty pages',
      (tester) async {
    final api = _MentionApi();
    api.apiClient.response = (query) async {
      if (query['cursor'] == null) {
        return api.apiClient.page(query,
            items: [],
            next:
                'https://webexapis.com/v1/memberships?roomId=room-a&cursor=next');
      }
      return api.apiClient.page(query);
    };
    await _show(tester, api);
    await _type(tester, '@ali');
    expect(api.apiClient.requests, hasLength(2));
    expect(
        api.apiClient.requests.every((request) =>
            request.path == '/memberships' &&
            request.query['roomId'] == 'room-a'),
        isTrue);
    expect(find.text('Alice Cooper'), findsOneWidget);
    expect(api.apiClient.requests.any((request) => request.path == '/people'),
        isFalse);
  });

  for (final link in [
    'https://evil.example/v1/memberships?roomId=room-a',
    'https://webexapis.com/v1/memberships?roomId=room-b',
  ]) {
    testWidgets('hostile pagination $link is rejected without a second request',
        (tester) async {
      final api = _MentionApi();
      api.apiClient.response =
          (query) async => api.apiClient.page(query, items: [], next: link);
      await _show(tester, api);
      await _type(tester, '@ali');
      expect(api.apiClient.requests, hasLength(1));
      expect(find.text('Retry participants'), findsOneWidget);
      expect(find.textContaining('evil.example'), findsNothing);
    });
  }

  testWidgets(
      'wrong-room membership responses cannot become selectable mentions',
      (tester) async {
    final api = _MentionApi();
    api.apiClient.members[0]['roomId'] = 'different-room';
    await _show(tester, api);
    await _type(tester, '@');
    expect(
        find.byKey(const ValueKey('mention-person-$_aliceId')), findsNothing);
    expect(find.byKey(const ValueKey('mention-person-$_secondId')),
        findsOneWidget);
  });

  testWidgets('participant popup stays bounded in a 320px constrained viewport',
      (tester) async {
    tester.view.physicalSize = const Size(320, 300);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);
    final api = _MentionApi();
    api.apiClient.members = List.generate(
        20,
        (index) => {
              'personId': 'person-$index',
              'personDisplayName': 'Long Participant Name $index',
              'personEmail': 'long-participant-$index@example.com',
            });
    await _show(tester, api);
    await _type(tester, '@');
    final size =
        tester.getSize(find.byKey(const ValueKey('participant-picker')));
    expect(size.width, lessThanOrEqualTo(320));
    expect(size.height, lessThanOrEqualTo(100));
    expect(tester.takeException(), isNull);
    await tester.sendKeyEvent(LogicalKeyboardKey.escape);
    await tester.pump();
    expect(api.sent, isEmpty);
  });

  testWidgets(
      'keyboard-selected participants without email remain visible after scrolling',
      (tester) async {
    final api = _MentionApi();
    api.apiClient.members = List.generate(
        20,
        (index) => {
              'personId': 'no-email-$index',
              'personDisplayName': 'Person ${index.toString().padLeft(2, '0')}',
            });
    await _show(tester, api);
    await _type(tester, '@Person');
    for (var index = 0; index < 9; index++) {
      await tester.sendKeyEvent(LogicalKeyboardKey.arrowDown);
      await tester.pump();
    }
    final selected = find.byKey(const ValueKey('mention-person-no-email-9'));
    expect(selected.hitTestable(), findsOneWidget,
        reason: 'The highlighted row must be on-screen for keyboard users.');
    expect(tester.widget<ListTile>(selected).selected, isTrue);
    await tester.sendKeyEvent(LogicalKeyboardKey.enter);
    await tester.pump();
    expect(_controller(tester).text, '@Person 09 ');
    expect(api.sent, isEmpty);
  });

  testWidgets('lookup errors can retry without discarding the draft',
      (tester) async {
    final api = _MentionApi();
    api.apiClient.fail = true;
    await _show(tester, api);
    await _type(tester, 'Please @ali');
    expect(find.text('Retry participants'), findsOneWidget);
    expect(find.textContaining('Private transport'), findsNothing);
    expect(_controller(tester).text, 'Please @ali');
    api.apiClient.fail = false;
    await tester.tap(find.text('Retry participants'));
    await tester.pump();
    expect(find.text('Alice Cooper'), findsOneWidget);
    await _pick(tester);
    api.failSend = true;
    await _send(tester);
    expect(_controller(tester).text, 'Please @Alice Cooper ');
    api.failSend = false;
    await tester.tap(find.text('Retry'));
    await tester.pump();
    expect(api.sent.last['markdown'],
        'Please <@personId:$_aliceId|Alice Cooper> ');
  });

  testWidgets(
      'late room results and mention selections cannot cross room switches',
      (tester) async {
    final api = _MentionApi();
    final pending = Completer<Response<dynamic>>();
    api.apiClient.response = (_) => pending.future;
    await _show(tester, api);
    await _type(tester, '@ali');
    await _show(tester, api, room: 'room-b');
    pending.complete(api.apiClient.page({'roomId': 'room-a'}));
    await tester.pump();
    expect(_controller(tester).text, isEmpty);
    expect(find.text('Alice Cooper'), findsNothing);
    api.apiClient.response = null;
    await _type(tester, '@ali');
    await _pick(tester);
    await _send(tester);
    expect(api.sent.single['roomId'], 'room-b');
    expect(api.apiClient.requests.last.query['roomId'], 'room-b');
  });

  testWidgets('account generation and API replacement discard old participants',
      (tester) async {
    final oldApi = _MentionApi();
    final pending = Completer<Response<dynamic>>();
    oldApi.apiClient.response = (_) => pending.future;
    await _show(tester, oldApi);
    await _type(tester, '@ali');
    app.currentAccountGeneration++;
    final nextApi = _MentionApi();
    nextApi.apiClient.members[0]['personDisplayName'] = 'New Account Person';
    await _show(tester, nextApi);
    pending.complete(oldApi.apiClient.page({'roomId': 'room-a'}));
    await tester.pump();
    expect(_controller(tester).text, isEmpty);
    expect(find.text('Alice Cooper'), findsNothing);
    await _type(tester, '@New Account');
    expect(find.text('New Account Person'), findsOneWidget);
    expect(oldApi.sent, isEmpty);
    expect(nextApi.apiClient.requests, hasLength(1));
  });
}
