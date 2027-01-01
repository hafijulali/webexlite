import 'dart:async';
import 'dart:io';

import 'package:dio/dio.dart';
import 'package:webexlite/core/theme/material_compat.dart';
import 'package:flutter/gestures.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:hive_ce/hive.dart';
import 'package:packer/network/apiclient.dart';
import 'package:provider/provider.dart';
import 'package:webexapis/webexapis.dart';
import 'package:webexlite/core/accounts/account_coordinator.dart';
import 'package:webexlite/core/accounts/account_model.dart';
import 'package:webexlite/core/accounts/account_storage.dart';
import 'package:webexlite/core/services/message_drafts.dart';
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
  Future<Map<String, dynamic>>? sendResponse;

  @override
  Future<Map<String, dynamic>> postMessage(Map<String, dynamic> message) async {
    sent.add(Map<String, dynamic>.from(message));
    if (failSend) throw StateError('temporary send failure');
    final response = sendResponse;
    if (response != null) return response;
    return {'id': 'confirmed'};
  }

  @override
  dynamic noSuchMethod(Invocation invocation) =>
      throw UnsupportedError('${invocation.memberName}');
}

// Widget tests use fake async; normal service tests below cover real Hive IO.
class _MemoryPreferences implements Box<dynamic> {
  final _values = <dynamic, dynamic>{};
  @override
  bool get isOpen => true;
  @override
  dynamic get(dynamic key, {dynamic defaultValue}) =>
      _values[key] ?? defaultValue;
  @override
  Future<void> put(dynamic key, dynamic value) async {
    _values[key] = value;
  }

  @override
  dynamic noSuchMethod(Invocation invocation) =>
      throw UnsupportedError('${invocation.memberName}');
}

class _DraftAccount extends Fake implements AccountCoordinator {
  _DraftAccount(this.currentContext);

  @override
  final AccountContext currentContext;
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

  group('room roster DB cache', () {
    late Directory directory;
    late Box<dynamic> box;
    late Box<dynamic>? previous;
    setUp(() async {
      directory = await Directory.systemTemp.createTemp('room-roster-');
      Hive.init(directory.path);
      box = await Hive.openBox<dynamic>('account-a');
      previous = app.accountPreferencesDatabase;
      app.accountPreferencesDatabase = box;
    });
    tearDown(() async {
      app.accountPreferencesDatabase = previous;
      await Hive.close();
      await directory.delete(recursive: true);
    });

    test('hit preserves fetched time and expires at exactly eight hours',
        () async {
      final api = _MentionApi();
      var now = DateTime.utc(2026, 12, 1);
      final first = RoomParticipants(api, now: () => now);
      await first.load('room-a', isCurrent: () => true);
      final fetchedAt = first.fetchedAt;
      now = now.add(const Duration(hours: 7, minutes: 59));
      final hit = RoomParticipants(api, now: () => now);
      await hit.load('room-a', isCurrent: () => true);
      expect(hit.fetchedAt, fetchedAt);
      expect(api.apiClient.requests, hasLength(1));
      now = now.add(const Duration(minutes: 1));
      await RoomParticipants(api, now: () => now)
          .load('room-a', isCurrent: () => true);
      expect(api.apiClient.requests, hasLength(2));
    });

    test('rooms and preference boxes isolate complete empty rosters', () async {
      final api = _MentionApi();
      api.apiClient.members = [];
      Future<List<RoomParticipant>> load(String room) =>
          RoomParticipants(api).load(room, isCurrent: () => true);
      await load('room-a');
      expect(await load('room-a'), isEmpty);
      await load('room-b');
      app.accountPreferencesDatabase = await Hive.openBox<dynamic>('account-b');
      await load('room-a');
      expect(api.apiClient.requests, hasLength(3));
    });

    test('malformed future and expired records are misses', () async {
      final api = _MentionApi();
      final now = DateTime.utc(2026, 12, 1);
      for (final record in [
        'bad',
        {
          'fetchedAt':
              now.add(const Duration(seconds: 1)).millisecondsSinceEpoch,
          'people': []
        },
        {
          'fetchedAt':
              now.subtract(const Duration(hours: 8)).millisecondsSinceEpoch,
          'people': []
        },
        {
          'fetchedAt': now.millisecondsSinceEpoch,
          'people': [
            {'personId': '<bad>', 'name': 'Bad', 'email': ''}
          ]
        },
      ]) {
        await box.put('roomParticipants.v1', {'room-a': record});
        expect(
            await RoomParticipants(api, now: () => now)
                .load('room-a', isCurrent: () => true),
            hasLength(2));
      }
      expect(api.apiClient.requests, hasLength(4));
    });

    test('duplicate cached participant IDs trigger safe network repair',
        () async {
      final api = _MentionApi();
      await box.put('roomParticipants.v1', {
        'room-a': {
          'fetchedAt': DateTime.now().millisecondsSinceEpoch,
          'people': [
            for (var i = 0; i < 2; i++)
              {
                'personId': _aliceId,
                'name': 'Alice $i',
                'email': 'alice@example.com'
              }
          ]
        }
      });
      final roster =
          await RoomParticipants(api).load('room-a', isCurrent: () => true);
      expect(roster.map((person) => person.personId).toSet(), hasLength(2));
      expect(api.apiClient.requests, hasLength(1));
    });

    test('out of range cached timestamp falls back to network', () async {
      final api = _MentionApi();
      await box.put('roomParticipants.v1', {
        'room-a': {'fetchedAt': -8640000000000001, 'people': []}
      });
      expect(await RoomParticipants(api).load('room-a', isCurrent: () => true),
          hasLength(2));
      expect(api.apiClient.requests, hasLength(1));
    });

    test('stale provided API cannot read or write published account roster',
        () async {
      final stale = _MentionApi();
      final active = _MentionApi();
      final previous = app.activeWebexApi.value;
      app.activeWebexApi.value = active;
      addTearDown(() => app.activeWebexApi.value = previous);
      await RoomParticipants(active).load('room-a', isCurrent: () => true);
      final before = box.get('roomParticipants.v1');
      await expectLater(
          RoomParticipants(stale).load('room-a', isCurrent: () => true),
          throwsStateError);
      await expectLater(
          RoomParticipants(stale).load('room-b', isCurrent: () => true),
          throwsStateError);
      expect(stale.apiClient.requests, isEmpty);
      expect(box.get('roomParticipants.v1'), before);
    });

    test('failed pagination never saves a partial roster', () async {
      final api = _MentionApi();
      api.apiClient.response = (query) async {
        if (query['cursor'] != null) throw StateError('page failed');
        return api.apiClient.page(query, next: '?roomId=room-a&cursor=next');
      };
      await expectLater(
          RoomParticipants(api).load('room-a', isCurrent: () => true),
          throwsStateError);
      expect(box.get('roomParticipants.v1'), isNull);
    });

    test('concurrent callers share fetch without borrowing caller lifetime',
        () async {
      final api = _MentionApi();
      final pending = Completer<Response<dynamic>>();
      api.apiClient.response = (_) => pending.future;
      var current = true;
      final first =
          RoomParticipants(api).load('room-a', isCurrent: () => current);
      final rejected = expectLater(first, throwsStateError);
      final second =
          RoomParticipants(api).load('room-a', isCurrent: () => true);
      expect(api.apiClient.requests, hasLength(1));
      current = false;
      pending.complete(api.apiClient.page({'roomId': 'room-a'}));
      await rejected;
      expect(await second, hasLength(2));
    });

    test('generation box replacement and restore fence reject late fetches',
        () async {
      final api = _MentionApi();
      final second = await Hive.openBox<dynamic>('account-b');
      final publishedApi = app.activeWebexApi.value;
      for (final mutate in <void Function()>[
        () => app.currentAccountGeneration++,
        () => app.accountPreferencesDatabase = second,
        () => app.databaseRestoreInProgress.value = true,
        () => app.activeWebexApi.value = _MentionApi(),
      ]) {
        app.accountPreferencesDatabase = box;
        final pending = Completer<Response<dynamic>>();
        api.apiClient.response = (_) => pending.future;
        final result =
            RoomParticipants(api).load('room-a', isCurrent: () => true);
        final assertion = expectLater(result, throwsStateError);
        mutate();
        pending.complete(api.apiClient.page({'roomId': 'room-a'}));
        await assertion;
        app.databaseRestoreInProgress.value = false;
        app.activeWebexApi.value = publishedApi;
        expect(box.get('roomParticipants.v1'), isNull);
        expect(second.get('roomParticipants.v1'), isNull);
      }
    });

    test('missing or closed preferences still permits network lookup',
        () async {
      final api = _MentionApi();
      app.accountPreferencesDatabase = null;
      expect(await RoomParticipants(api).load('room-a', isCurrent: () => true),
          hasLength(2));
      app.accountPreferencesDatabase = box;
      await box.close();
      expect(await RoomParticipants(api).load('room-a', isCurrent: () => true),
          hasLength(2));
    });

    test('refreshing another room preserves stale offline roster data',
        () async {
      final api = _MentionApi();
      var now = DateTime.utc(2026, 12, 1);
      await RoomParticipants(api, now: () => now)
          .load('room-a', isCurrent: () => true);
      now = now.add(const Duration(hours: 9));
      await RoomParticipants(api, now: () => now)
          .load('room-b', isCurrent: () => true);
      expect((box.get('roomParticipants.v1') as Map).containsKey('room-a'),
          isTrue);
    });

    test('cache retains at most one hundred rooms', () async {
      final api = _MentionApi();
      final now = DateTime.utc(2026, 12, 1);
      await box.put('roomParticipants.v1', {
        'expired': {'fetchedAt': 0, 'people': []}
      });
      for (var index = 0; index < 102; index++) {
        await RoomParticipants(api, now: () => now)
            .load('room-$index', isCurrent: () => true);
      }
      final cached = box.get('roomParticipants.v1') as Map;
      expect(cached, hasLength(100));
      expect(cached.containsKey('expired'), isFalse);
      expect(cached.containsKey('room-101'), isTrue);
    });
  });

  testWidgets('stale cached participants stay selectable during held refresh',
      (tester) async {
    final previous = app.accountPreferencesDatabase;
    final box = _MemoryPreferences();
    app.accountPreferencesDatabase = box;
    addTearDown(() => app.accountPreferencesDatabase = previous);
    await box.put('roomParticipants.v1', {
      'room-a': {
        'fetchedAt': DateTime.now()
            .subtract(const Duration(hours: 9))
            .millisecondsSinceEpoch,
        'people': [
          {
            'personId': _aliceId,
            'name': 'Cached Alice',
            'email': 'alice@example.com'
          }
        ],
      }
    });
    final api = _MentionApi();
    final pending = Completer<Response<dynamic>>();
    api.apiClient.response = (_) => pending.future;
    await _show(tester, api);
    await _type(tester, '@ali');
    expect(find.text('Cached Alice'), findsOneWidget);
    await _pick(tester);
    expect(_controller(tester).text, '@Cached Alice ');
    pending.completeError(StateError('offline'));
    await tester.pump();
    await _type(tester, '@ali');
    expect(find.text('Cached Alice'), findsOneWidget);
    await tester.pumpWidget(const SizedBox());
  });

  testWidgets(
      'stale failure keeps retry visible and retries on later target demand',
      (tester) async {
    final previous = app.accountPreferencesDatabase;
    final box = _MemoryPreferences();
    app.accountPreferencesDatabase = box;
    addTearDown(() => app.accountPreferencesDatabase = previous);
    await box.put('roomParticipants.v1', {
      'room-a': {
        'fetchedAt': DateTime.now()
            .subtract(const Duration(hours: 9))
            .millisecondsSinceEpoch,
        'people': [
          {
            'personId': _aliceId,
            'name': 'Cached Alice',
            'email': 'alice@example.com'
          }
        ]
      }
    });
    final api = _MentionApi();
    api.apiClient.fail = true;
    await _show(tester, api);
    await _type(tester, '@ali');
    expect(find.text('Cached Alice'), findsOneWidget);
    expect(find.text('Retry participants'), findsOneWidget);
    await _type(tester, 'plain');
    await _type(tester, '@alic');
    expect(api.apiClient.requests, hasLength(1));
    await _type(tester, 'plain');
    await tester.pump(const Duration(seconds: 31));
    api.apiClient.fail = false;
    await _type(tester, '@ali');
    expect(api.apiClient.requests, hasLength(2));
    expect(find.text('Alice Cooper'), findsOneWidget);
    await tester.pumpWidget(const SizedBox());
  });

  testWidgets(
      'query misses refresh once while matching cached queries stay local',
      (tester) async {
    final api = _MentionApi();
    await _show(tester, api);
    await _type(tester, '@ali');
    await _type(tester, '@alice');
    expect(api.apiClient.requests, hasLength(1));
    api.apiClient.members.add({
      'personId': 'new-person',
      'personDisplayName': 'Zelda',
      'personEmail': ''
    });
    await _type(tester, '@zel');
    expect(find.text('Zelda'), findsOneWidget);
    await _type(tester, '@missing');
    await _type(tester, '@missing-more');
    expect(api.apiClient.requests, hasLength(2));
    await tester.pumpWidget(const SizedBox());
  });

  testWidgets('first query against fresh cache refreshes a missing result',
      (tester) async {
    final previous = app.accountPreferencesDatabase;
    app.accountPreferencesDatabase = _MemoryPreferences();
    addTearDown(() => app.accountPreferencesDatabase = previous);
    final api = _MentionApi();
    await RoomParticipants(api).load('room-a', isCurrent: () => true);
    api.apiClient.members.add({
      'personId': 'new-person',
      'personDisplayName': 'Zelda',
      'personEmail': ''
    });
    await _show(tester, api);
    await _type(tester, '@zel');
    expect(find.text('Zelda'), findsOneWidget);
    expect(api.apiClient.requests, hasLength(2));
    await tester.pumpWidget(const SizedBox());
  });

  testWidgets(
      'wheel reveals buffered matches but programmatic scroll stays local',
      (tester) async {
    final api = _MentionApi();
    api.apiClient.members = [
      for (var i = 0; i < 60; i++)
        {
          'personId': 'person-$i',
          'personDisplayName': 'Person ${i.toString().padLeft(2, '0')}',
          'personEmail': ''
        }
    ];
    await _show(tester, api);
    await _type(tester, '@');
    final scroll = find.descendant(
        of: find.byKey(const ValueKey('participant-picker')),
        matching: find.byType(SingleChildScrollView));
    final position = tester.getCenter(scroll);
    await tester.sendEventToBinding(PointerScrollEvent(
        position: position, scrollDelta: const Offset(0, 4000)));
    await tester.pump();
    expect(find.text('Person 59'), findsOneWidget);
    expect(api.apiClient.requests, hasLength(1));
    final controller = tester.widget<SingleChildScrollView>(scroll).controller!;
    controller.jumpTo(controller.position.maxScrollExtent);
    await tester.pump();
    expect(api.apiClient.requests, hasLength(1));
    controller.jumpTo(0);
    await tester.pump();
    await tester.sendEventToBinding(PointerScrollEvent(
        position: position, scrollDelta: const Offset(0, 5000)));
    await tester.pump();
    expect(api.apiClient.requests, hasLength(2));
    for (var i = 0; i < 5; i++) {
      await tester.sendKeyEvent(LogicalKeyboardKey.arrowDown);
      await tester.pump();
    }
    expect(api.apiClient.requests, hasLength(2));
    await tester.pumpWidget(const SizedBox());
  });

  testWidgets('scroll reveals buffered local matches before one demand refresh',
      (tester) async {
    final api = _MentionApi();
    api.apiClient.members = [
      for (var i = 0; i < 60; i++)
        {
          'personId': 'person-$i',
          'personDisplayName': 'Person ${i.toString().padLeft(2, '0')}',
          'personEmail': ''
        }
    ];
    await _show(tester, api);
    await _type(tester, '@');
    final scroll = find.descendant(
        of: find.byKey(const ValueKey('participant-picker')),
        matching: find.byType(SingleChildScrollView));
    await tester.drag(scroll, const Offset(0, -4000));
    await tester.pump();
    expect(find.text('Person 59'), findsOneWidget);
    expect(api.apiClient.requests, hasLength(1));
    for (var i = 0; i < 3; i++) {
      await tester.drag(scroll, const Offset(0, -4000));
      await tester.pump();
    }
    expect(api.apiClient.requests, hasLength(2));
    await _type(tester, '@Person 59');
    expect(find.text('Person 59'), findsOneWidget);
    await tester.pumpWidget(const SizedBox());
  });

  testWidgets('complete room roster survives composer recreation in account DB',
      (tester) async {
    final box = _MemoryPreferences();
    final previous = app.accountPreferencesDatabase;
    app.accountPreferencesDatabase = box;
    addTearDown(() {
      app.accountPreferencesDatabase = previous;
    });
    final api = _MentionApi();
    await _show(tester, api);
    await _type(tester, '@ali');
    await tester.pumpWidget(const SizedBox());
    await _show(tester, api);
    await _type(tester, '@ali');
    expect(find.text('Alice Cooper'), findsOneWidget);
    expect(api.apiClient.requests, hasLength(1));
    await tester.pumpWidget(const SizedBox());
  });

  testWidgets('expired hidden picker refetches on demand, not every keystroke',
      (tester) async {
    final api = _MentionApi();
    await _show(tester, api);
    await _type(tester, '@ali');
    await _type(tester, '@alic');
    expect(api.apiClient.requests, hasLength(1));
    await _type(tester, 'plain draft');
    await tester.pump(const Duration(hours: 8));
    expect(api.apiClient.requests, hasLength(1));
    await _type(tester, '@ali');
    expect(api.apiClient.requests, hasLength(2));
    await tester.pumpWidget(const SizedBox());
  });

  testWidgets('open picker refreshes its roster after eight hours',
      (tester) async {
    final api = _MentionApi();
    await _show(tester, api);
    await _type(tester, '@ali');
    api.apiClient.members[0]['personDisplayName'] = 'Alice Updated';
    await tester.pump(const Duration(hours: 8));
    await tester.pump();
    expect(api.apiClient.requests, hasLength(2));
    expect(find.text('Alice Updated'), findsOneWidget);
    await tester.pumpWidget(const SizedBox());
  });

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

  test('durable draft round trip retains chosen mention identity without email',
      () {
    final original = MentionDraftController();
    original.value = const TextEditingValue(
        text: '@ali', selection: TextSelection.collapsed(offset: 4));
    original.choose(const RoomParticipant(
        personId: _aliceId, name: 'Alice Cooper', email: 'alice@example.com'));
    final snapshot = original.draftSnapshot();
    expect(snapshot.toString(), isNot(contains('alice@example.com')));
    final restored = MentionDraftController()..restoreDraft(snapshot);
    expect(
        restored.message(roomId: 'room-a'), original.message(roomId: 'room-a'));
    expect(restored.selection, original.selection);
    restored.text = 'Edited label';
    expect(restored.message(roomId: 'room-a').containsKey('markdown'), isFalse);
    original.dispose();
    restored.dispose();
  });

  test('malformed persisted mention spans never invent identities', () {
    final controller = MentionDraftController();
    controller.restoreDraft({
      'text': '@Alice Cooper ',
      'selectionBase': 999,
      'selectionExtent': -3,
      'mentions': [
        {'start': -1, 'end': 13, 'personId': _aliceId, 'name': 'Alice Cooper'},
        {'start': 0, 'end': 13, 'personId': '<unsafe>', 'name': 'Alice Cooper'},
      ]
    });
    expect(controller.text, '@Alice Cooper ');
    expect(
        controller.message(roomId: 'room-a').containsKey('markdown'), isFalse);
    expect(controller.selection.isValid, isTrue);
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

  testWidgets('confirmed send clears the draft after caret and IME changes',
      (tester) async {
    final response = Completer<Map<String, dynamic>>();
    final api = _MentionApi()..sendResponse = response.future;
    await _show(tester, api);
    await _type(tester, 'Submitted draft');
    final controller = _controller(tester);
    controller.value = controller.value.copyWith(
      composing: const TextRange(start: 10, end: 15),
    );
    await _send(tester);
    expect(controller.text, 'Submitted draft');
    expect(api.sent.single['text'], 'Submitted draft');

    controller.value = controller.value.copyWith(
      selection: const TextSelection.collapsed(offset: 2),
      composing: TextRange.empty,
    );
    response.complete({'id': 'confirmed'});
    await tester.pump();

    expect(controller.text, isEmpty);
    final sendButton = tester.widget<IconButton>(
        find.widgetWithIcon(IconButton, Icons.send_outlined));
    expect(sendButton.onPressed, isNull);
  });

  testWidgets('confirmed send preserves a newer mention with the same text',
      (tester) async {
    final response = Completer<Map<String, dynamic>>();
    final api = _MentionApi()..sendResponse = response.future;
    await _show(tester, api);
    await _type(tester, '@ali');
    await _pick(tester);
    final controller = _controller(tester) as MentionDraftController;
    final submitted = controller.draftSnapshot();
    await _send(tester);
    expect(api.sent.single['markdown'], '<@personId:$_aliceId|Alice Cooper> ');

    final mention = (submitted['mentions'] as List).single as Map;
    controller.restoreDraft({
      ...submitted,
      'mentions': [
        {...mention, 'personId': _secondId},
      ],
    });
    response.complete({'id': 'confirmed'});
    await tester.pump();

    expect(controller.text, '@Alice Cooper ');
    expect(controller.message(roomId: 'room-a')['markdown'],
        '<@personId:$_secondId|Alice Cooper> ');
  });

  testWidgets('confirmed send clears an identical stored draft after a rewrite',
      (tester) async {
    const uid = '11111111-1111-4111-8111-111111111111';
    const target = DraftTarget('room-a');
    const submitted = 'Submitted draft';
    final response = Completer<Map<String, dynamic>>();
    final api = _MentionApi()..sendResponse = response.future;
    final box = await Hive.openBox<dynamic>(
        AccountStorage.namespace(uid, 'drafts'),
        bytes: Uint8List(0));
    final lease = messageDrafts.bind(accountUid: uid, box: box);
    final previousAccount = app.accountCoordinator;
    app.accountCoordinator = _DraftAccount(AccountContext(
      uid: uid,
      epoch: 1,
      api: api,
      storage: AccountBoxes({'drafts': box}),
      account: AccountRecord(
        uid: uid,
        userId: 'synthetic-user',
        authState: AccountAuthState.signInRequired,
      ),
    ));
    addTearDown(() async {
      app.accountCoordinator = previousAccount;
      messageDrafts.detach();
      await messageDrafts.drain;
      await box.close();
    });
    await _show(tester, api);
    await _type(tester, submitted);
    final sentRevision = lease.read(target)!.revision;
    final controller = _controller(tester);

    await tester.tap(find.byTooltip('Send message'));
    controller.text = '$submitted ';
    controller.text = submitted;
    await tester.pump();
    expect(api.sent.single['text'], submitted);
    expect(_controller(tester).text, submitted);
    expect(lease.read(target)!.revision, isNot(sentRevision));

    response.complete({'id': 'confirmed'});
    await tester.pump();
    expect(_controller(tester).text, isEmpty);
    expect(lease.read(target)?.snapshot['text'] ?? '', isEmpty);
  }, variant: TargetPlatformVariant.only(TargetPlatform.android));

  testWidgets('confirmed send ignores queued Android keyboard edits',
      (tester) async {
    const submitted = 'Submitted draft';
    final response = Completer<Map<String, dynamic>>();
    final api = _MentionApi()..sendResponse = response.future;
    await _show(tester, api);
    await _type(tester, submitted);
    expect(tester.testTextInput.isVisible, isTrue);
    tester.testTextInput.updateEditingValue(const TextEditingValue(
      text: submitted,
      selection: TextSelection.collapsed(offset: submitted.length),
      composing: TextRange(start: 10, end: submitted.length),
    ));
    await tester.pump();

    await tester.tap(find.byTooltip('Send message'));
    tester.testTextInput.enterText('$submitted ');
    await tester.idle();
    expect(api.sent.single['text'], submitted);
    expect(_controller(tester).text, submitted);

    response.complete({'id': 'confirmed'});
    await tester.idle();
    expect(_controller(tester).text, isEmpty);
    tester.testTextInput.enterText(submitted);
    await tester.pumpAndSettle();
    expect(_controller(tester).text, isEmpty);

    expect(tester.testTextInput.isVisible, isTrue);
    tester.testTextInput.enterText('New draft');
    await tester.pump();
    expect(_controller(tester).text, 'New draft');
  }, variant: TargetPlatformVariant.only(TargetPlatform.android));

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
