import 'dart:async';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:hive_ce/hive.dart';
import 'package:webexapis/routes/messages/model.dart';
import 'package:webexapis/routes/rooms/model.dart';
import 'package:webexapis/webexapis.dart';
import 'package:webexlite/core/services/local_unread.dart';
import 'package:webexlite/init.dart' as app;

class UnreadApi implements WebexApis {
  @override
  dynamic noSuchMethod(Invocation invocation) =>
      throw UnsupportedError('${invocation.memberName}');
  String person = 'me';
  Completer<Map<String, dynamic>>? identity;
  bool identityFails = false;
  Future<Map<String, dynamic>> Function()? response;
  Future<Map<String, dynamic>> Function(String? before)? pagedResponse;
  List<Message> messages = [unreadMessage(1)];
  int requests = 0;
  @override
  Future<Map<String, dynamic>> getMe() async {
    if (identityFails) throw StateError('Identity offline');
    return identity == null ? {'id': person} : await identity!.future;
  }

  @override
  Future<Map<String, dynamic>> getMessages(
      {int max = 10, String roomId = '', String? before, String? after}) async {
    expect(after, isNull);
    requests++;
    if (pagedResponse != null) return pagedResponse!(before);
    if (response != null) return response!();
    return {'items': messages.map((m) => m.toJson()).toList()};
  }
}

Message unreadMessage(int minute,
        {String person = 'other', String room = 'r'}) =>
    Message(
        id: 'm$minute-$person',
        roomId: room,
        roomType: 'group',
        personId: person,
        text: 'Message $minute',
        created: DateTime.utc(2026, 11, 29, 0, minute));
Room unreadRoom(int minute, {String title = 'Space'}) => Room(
    id: 'r',
    title: title,
    type: 'group',
    creatorId: 'me',
    created: '',
    lastActivity: DateTime.utc(2026, 11, 29, 0, minute).toIso8601String());

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  late Directory directory;
  late Box<dynamic> box;
  late UnreadApi api;
  late LocalUnread unread;
  setUp(() async {
    app.currentAccountGeneration = 0;
    directory = await Directory.systemTemp.createTemp('webex-unread-');
    Hive.init(directory.path);
    box = await Hive.openBox<dynamic>('settings');
    api = UnreadApi();
    unread = LocalUnread(api: api, settings: box);
  });
  tearDown(() async {
    unread.dispose();
    await Hive.close();
    await directory.delete(recursive: true);
  });

  test(
      'first observation baselines history; only incoming messages mark unread',
      () async {
    await unread.observeRooms([unreadRoom(1)]);
    expect(unread.hasUnread('r'), isFalse);
    api.messages = [unreadMessage(2, person: 'me'), unreadMessage(1)];
    await unread.observeRooms([unreadRoom(2)]);
    expect(unread.hasUnread('r'), isFalse);
    api.messages.insert(0, unreadMessage(3));
    await unread.observeRooms([unreadRoom(3)]);
    expect(unread.hasUnread('r'), isTrue);
  });

  test('metadata changes do not request messages or manufacture unread',
      () async {
    await unread.observeRooms([unreadRoom(1)]);
    await unread.observeRooms([unreadRoom(1, title: 'Renamed')]);
    expect(api.requests, 1);
    expect(unread.hasUnread('r'), isFalse);
  });

  test('unchanged refresh does not strand the next changed-room verification',
      () async {
    await unread.observeRooms([unreadRoom(1)]);
    await unread.observeRooms([unreadRoom(1)]);
    api.messages = [unreadMessage(2)];
    await unread.observeRooms([unreadRoom(2)]);
    expect(unread.hasUnread('r'), isTrue);
  });

  test('busy rooms verify before pages to find incoming behind own messages',
      () async {
    await unread.observeRooms([unreadRoom(1)]);
    var page = 0;
    api.response = () async {
      page++;
      return {
        'items': (page == 1
                ? List.generate(
                    100, (i) => unreadMessage(200 - i, person: 'me'))
                : [unreadMessage(2), unreadMessage(1)])
            .map((message) => message.toJson())
            .toList()
      };
    };
    await unread.observeRooms([unreadRoom(200)]);
    expect(page, 2);
    expect(unread.hasUnread('r'), isTrue);
  });

  test('read watermark is bounded by displayed messages and never regresses',
      () async {
    await unread.observeRooms([unreadRoom(1)]);
    api.messages = [unreadMessage(3), unreadMessage(2)];
    await unread.observeRooms([unreadRoom(3)]);
    unread.acknowledgeRendered('r', [unreadMessage(2)]);
    expect(unread.hasUnread('r'), isTrue);
    unread.acknowledgeRendered('r', [unreadMessage(99, room: 'wrong')]);
    expect(unread.hasUnread('r'), isTrue);
    unread.acknowledgeRendered('r', [unreadMessage(3)]);
    expect(unread.hasUnread('r'), isFalse);
    unread.acknowledgeRendered('r', [unreadMessage(1)]);
    await unread.observeRooms([unreadRoom(3)]);
    expect(unread.hasUnread('r'), isFalse);
  });

  test(
      'bounded recovery continues beyond 1000 own messages across refresh and restart',
      () async {
    await unread.observeRooms([unreadRoom(1)]);
    final backlog = [
      ...List.generate(1101, (i) => unreadMessage(1103 - i, person: 'me')),
      unreadMessage(2),
      unreadMessage(1),
    ];
    api.pagedResponse = (before) async => {
          'items': backlog
              .where((message) =>
                  before == null ||
                  message.created!.isBefore(DateTime.parse(before)))
              .take(100)
              .map((message) => message.toJson())
              .toList(),
        };
    final initial = api.requests;
    await unread.observeRooms([unreadRoom(1103)]);
    expect(api.requests - initial, 10,
        reason: 'One observation has a finite request budget');
    expect(unread.hasUnread('r'), isFalse);
    final saved = box.get('local-unread-v1:me') as Map;
    expect((saved['r'] as Map)['checked'],
        unreadMessage(1).created!.microsecondsSinceEpoch,
        reason:
            'Unscanned history must not be skipped by a newer complete watermark');
    unread.dispose();
    unread = LocalUnread(api: api, settings: box);
    await unread.observeRooms([unreadRoom(1103)]);
    expect(unread.hasUnread('r'), isTrue,
        reason: 'A normal refresh must continue past the same ten head pages');
    expect(api.requests - initial, lessThanOrEqualTo(20));
  });

  test('new incoming head remains unread while an older recovery completes',
      () async {
    await unread.observeRooms([unreadRoom(1)]);
    final backlog = [
      ...List.generate(1101, (i) => unreadMessage(1103 - i, person: 'me')),
      unreadMessage(2),
      unreadMessage(1),
    ];
    api.pagedResponse = (before) async => {
          'items': backlog
              .where((message) =>
                  before == null ||
                  message.created!.isBefore(DateTime.parse(before)))
              .take(100)
              .map((message) => message.toJson())
              .toList(),
        };
    await unread.observeRooms([unreadRoom(1103)]);
    backlog.insert(0, unreadMessage(1200));
    await unread.observeRooms([unreadRoom(1200)]);
    unread.acknowledgeRendered('r', [unreadMessage(2)]);
    expect(unread.hasUnread('r'), isTrue,
        reason: 'Old scan completion cannot clear a newer incoming head');
    await unread.observeRooms([unreadRoom(1103)]);
    expect(unread.hasUnread('r'), isTrue);
  });

  test('forced same-hint head gap remains pending after old recovery completes',
      () async {
    await unread.observeRooms([unreadRoom(1)]);
    final backlog = [
      ...List.generate(1101, (i) => unreadMessage(1103 - i, person: 'me')),
      unreadMessage(2),
      unreadMessage(1),
    ];
    api.pagedResponse = (before) async => {
          'items': backlog
              .where((message) =>
                  before == null ||
                  message.created!.isBefore(DateTime.parse(before)))
              .take(100)
              .map((message) => message.toJson())
              .toList(),
        };
    final savedHint = unreadRoom(1103);
    await unread.observeRooms([savedHint]);
    backlog.insertAll(0, [
      ...List.generate(101, (i) => unreadMessage(1301 - i, person: 'me')),
      unreadMessage(1200),
    ]);
    await unread.observeRooms([savedHint], force: true);
    unread.acknowledgeRendered('r', [unreadMessage(2)]);
    expect(unread.hasUnread('r'), isFalse,
        reason: 'Only old incoming 2 was found through the old continuation');
    await unread.observeRooms([savedHint]);
    expect(unread.hasUnread('r'), isTrue,
        reason:
            'An unscanned newer head must survive the unchanged saved hint');
  });

  for (final failure in ['request error', 'invalid items', 'wrong room']) {
    test(
        'failed forced same-hint head probe retains intent across recovery: $failure',
        () async {
      await unread.observeRooms([unreadRoom(1)]);
      final backlog = [
        ...List.generate(1101, (i) => unreadMessage(1103 - i, person: 'me')),
        unreadMessage(2),
        unreadMessage(1),
      ];
      var failHead = false;
      api.pagedResponse = (before) async {
        if (failHead && before == null) {
          if (failure == 'request error') throw StateError('offline');
          if (failure == 'invalid items') return {'items': 'unverified'};
          return {
            'items': [unreadMessage(1200, room: 'wrong').toJson()]
          };
        }
        return {
          'items': backlog
              .where((message) =>
                  before == null ||
                  message.created!.isBefore(DateTime.parse(before)))
              .take(100)
              .map((message) => message.toJson())
              .toList()
        };
      };
      final hint = unreadRoom(1103);
      await unread.observeRooms([hint]);
      backlog.insertAll(0, [
        ...List.generate(101, (i) => unreadMessage(1301 - i, person: 'me')),
        unreadMessage(1200),
      ]);
      failHead = true;
      final attempts = api.requests;
      await unread.observeRooms([hint], force: true);
      expect(api.requests, attempts + 1,
          reason: 'Failed head probes must wait for a later observation');
      expect(unread.hasUnread('r'), isFalse);
      failHead = false;
      await unread.observeRooms([hint]);
      unread.acknowledgeRendered('r', [unreadMessage(2)]);
      expect(unread.hasUnread('r'), isFalse,
          reason:
              'Only old incoming 2 is covered before the pending head rescan');
      await unread.observeRooms([hint]);
      expect(unread.hasUnread('r'), isTrue,
          reason:
              'Finishing the old cursor must not discard incoming 1200 above its scan ceiling');
    });
  }

  test('new force arriving during successful verification remains queued',
      () async {
    await unread.observeRooms([unreadRoom(1)]);
    final held = Completer<Map<String, dynamic>>();
    var attempts = 0;
    api.response = () async {
      if (attempts++ == 0) return held.future;
      return {
        'items': [unreadMessage(3).toJson()]
      };
    };
    final first = unread.observeRooms([unreadRoom(1)], force: true);
    await Future<void>.delayed(Duration.zero);
    final newer = unread.observeRooms([unreadRoom(1)], force: true);
    held.complete({
      'items': [unreadMessage(2).toJson()]
    });
    await Future.wait([first, newer]);
    expect(api.requests, 3,
        reason: 'Completing an older scan must not consume a newer force');
    unread.acknowledgeRendered('r', [unreadMessage(2)]);
    expect(unread.hasUnread('r'), isTrue);
  });

  test(
      'restart detects messages since baseline and persists separate verified accounts',
      () async {
    await unread.observeRooms([unreadRoom(1)]);
    unread.dispose();
    unread = LocalUnread(api: api, settings: box);
    api.messages = [unreadMessage(2), unreadMessage(1)];
    await unread.observeRooms([unreadRoom(2)]);
    expect(unread.hasUnread('r'), isTrue);
    unread.dispose();
    api.person = 'second-person';
    unread = LocalUnread(api: api, settings: box);
    await unread.observeRooms([unreadRoom(2)]);
    expect(unread.hasUnread('r'), isFalse);
    unread.dispose();
    api.person = 'me';
    unread = LocalUnread(api: api, settings: box);
    await unread.observeRooms([unreadRoom(2)]);
    expect(unread.hasUnread('r'), isTrue);
  });

  test(
      'restart revalidates a cached activity hint once to catch missed updates',
      () async {
    await unread.observeRooms([unreadRoom(1)]);
    unread.dispose();
    unread = LocalUnread(api: api, settings: box);
    api.messages = [unreadMessage(2)];
    await unread.observeRooms([unreadRoom(1)]);
    expect(unread.hasUnread('r'), isTrue);
    final requests = api.requests;
    await unread.observeRooms([unreadRoom(1)]);
    expect(api.requests, requests, reason: 'No recurring per-room polling');
  });

  test('identity resolving across account change is discarded', () async {
    api.identity = Completer();
    final pending = unread.observeRooms([unreadRoom(1)]);
    app.currentAccountGeneration++;
    api.identity!.complete({'id': 'old-person'});
    await pending;
    expect(api.requests, 0);
    expect(box.keys, isEmpty);
    expect(unread.hasUnread('r'), isFalse);
  });

  test('failed identity verification retries on the next room observation',
      () async {
    api.identityFails = true;
    await unread.observeRooms([unreadRoom(1)]);
    expect(api.requests, 0);
    api.identityFails = false;
    await unread.observeRooms([unreadRoom(1)]);
    api.messages = [unreadMessage(2)];
    await unread.observeRooms([unreadRoom(2)]);
    expect(unread.hasUnread('r'), isTrue);
  });

  test('old incoming outside an own-message baseline does not become new',
      () async {
    api.messages = [unreadMessage(2, person: 'me')];
    await unread.observeRooms([unreadRoom(2)]);
    api.messages = [unreadMessage(2, person: 'me'), unreadMessage(1)];
    await unread.observeRooms([unreadRoom(3)]);
    expect(unread.hasUnread('r'), isFalse);
  });

  test(
      'failed verification retries same hint and retains unread on later failure',
      () async {
    await unread.observeRooms([unreadRoom(1)]);
    api.response = () async => throw StateError('offline');
    await unread.observeRooms([unreadRoom(2)]);
    expect(unread.hasUnread('r'), isFalse);
    api.response = null;
    api.messages = [unreadMessage(2)];
    await unread.observeRooms([unreadRoom(2)]);
    expect(unread.hasUnread('r'), isTrue);
    api.response = () async => throw StateError('offline');
    await unread.observeRooms([unreadRoom(3)]);
    expect(unread.hasUnread('r'), isTrue);
  });

  test('overlapping and stale responses cannot lose a newer incoming message',
      () async {
    await unread.observeRooms([unreadRoom(1)]);
    final old = Completer<Map<String, dynamic>>();
    api.response = () => old.future;
    final pending = unread.observeRooms([unreadRoom(2)]);
    await Future<void>.delayed(Duration.zero);
    api.response = null;
    api.messages = [unreadMessage(3)];
    final newer = unread.observeRooms([unreadRoom(3)]);
    old.complete({
      'items': [unreadMessage(2).toJson()]
    });
    await Future.wait([pending, newer]);
    unread.acknowledgeRendered('r', [unreadMessage(2)]);
    expect(unread.hasUnread('r'), isTrue);
    unread.acknowledgeRendered('r', [unreadMessage(3)]);
    expect(unread.hasUnread('r'), isFalse);
  });

  for (final failure in ['request error', 'invalid items', 'wrong room']) {
    test('forced unchanged-hint $failure retries on ordinary observation',
        () async {
      final room = unreadRoom(1);
      await unread.observeRooms([room]);
      final baseline = box.get('local-unread-v1:me');
      api.response = () async {
        if (failure == 'request error') throw StateError('offline');
        if (failure == 'invalid items') return {'items': 'unverified'};
        return {
          'items': [unreadMessage(2, room: 'wrong').toJson()]
        };
      };
      await unread.observeRooms([room], force: true);
      expect(api.requests, 2, reason: 'Failure must not retry in a tight loop');
      expect(unread.hasUnread('r'), isFalse);
      expect(box.get('local-unread-v1:me'), baseline,
          reason: 'A failed forced observation must preserve read watermarks');
      api.response = null;
      api.messages = [unreadMessage(2)];
      await unread.observeRooms([room]);
      expect(api.requests, 3,
          reason: 'The unchanged activity hint must be retried');
      expect(unread.hasUnread('r'), isTrue);
      await unread.observeRooms([room]);
      expect(api.requests, 3,
          reason: 'Successful verification restores hint caching');
    });
  }

  test('wrong-room or invalid message timestamps do not complete verification',
      () async {
    await unread.observeRooms([unreadRoom(1)]);
    api.messages = [unreadMessage(3, room: 'wrong')];
    await unread.observeRooms([unreadRoom(3)]);
    expect(unread.hasUnread('r'), isFalse);
    api.messages = [unreadMessage(3)];
    await unread.observeRooms([unreadRoom(3)]);
    expect(unread.hasUnread('r'), isTrue);
  });

  test('closed storage and disposal are nonfatal and suppress late callbacks',
      () async {
    await box.close();
    await unread.observeRooms([unreadRoom(1)]);
    api.messages = [unreadMessage(2)];
    await unread.observeRooms([unreadRoom(2)]);
    expect(unread.hasUnread('r'), isTrue);
    final held = Completer<Map<String, dynamic>>();
    api.response = () => held.future;
    final pending = unread.observeRooms([unreadRoom(3)]);
    await Future<void>.delayed(Duration.zero);
    unread.dispose();
    held.complete({
      'items': [unreadMessage(3).toJson()]
    });
    await pending;
  });
}
