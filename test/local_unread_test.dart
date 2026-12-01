import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:hive_ce/hive.dart';
import 'package:webexapis/routes/messages/model.dart';
import 'package:webexapis/routes/rooms/model.dart';
import 'package:webexapis/webexapis.dart';
import 'package:webexapis/core/apicontract.dart';
import 'package:webexlite/core/accounts/account_coordinator.dart';
import 'package:webexlite/core/accounts/account_model.dart';
import 'package:webexlite/core/accounts/account_storage.dart';
import 'package:webexlite/core/services/local_unread.dart';
import 'package:webexlite/init.dart' as app;

class _SavedAccount extends Fake implements AccountCoordinator {
  _SavedAccount(this.currentContext);
  @override
  final AccountContext currentContext;
  @override
  String get activeUid => currentContext.uid;
  @override
  bool get legacyMode => false;
}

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
  final unreadEvents =
      StreamController<Map<String, dynamic>>.broadcast(sync: true);
  @override
  Stream<Map<String, dynamic>> get mercuryMessages => unreadEvents.stream;
  Message? targeted;
  @override
  Future<Map<String, dynamic>> getMessage(String id,
      {String roomId = ''}) async {
    if (targeted == null) throw StateError('offline');
    return targeted!.toJson();
  }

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
    app.accountCoordinator = null;
    unread.dispose();
    await api.unreadEvents.close();
    await Hive.close();
    await directory.delete(recursive: true);
  });

  test('saved account hydrates unread immediately without online identity',
      () async {
    await unread.observeRooms([unreadRoom(1)]);
    api.messages.insert(0, unreadMessage(2));
    await unread.observeRooms([unreadRoom(2)]);
    expect(unread.hasUnread('r'), isTrue);
    unread.dispose();
    const uid = '11111111-1111-4111-8111-111111111111';
    final record = AccountRecord(
      uid: uid,
      userId: 'me',
      authState: AccountAuthState.signedIn,
      token: Token(
          accessToken: 'fixture',
          refreshToken: 'fixture',
          expiresIn: DateTime.utc(2030)),
    );
    app.accountCoordinator = _SavedAccount(AccountContext(
      uid: uid,
      epoch: app.currentAccountGeneration,
      api: api,
      storage: AccountBoxes({'preferences': box}),
      account: record,
    ));
    api.identity = Completer();
    unread = LocalUnread(api: api, settings: box);
    expect(unread.unreadMessages('r').map((m) => m.id), ['m2-other']);
    api.identity!.complete({'id': 'me'});
  });

  test('saved unread cannot hydrate through another API client', () async {
    await unread.observeRooms([unreadRoom(1)]);
    api.messages.insert(0, unreadMessage(2));
    await unread.observeRooms([unreadRoom(2)]);
    unread.dispose();
    const uid = '11111111-1111-4111-8111-111111111111';
    final other = UnreadApi();
    final record = AccountRecord(
        uid: uid,
        userId: 'me',
        authState: AccountAuthState.signedIn,
        token: Token(
            accessToken: 'fixture',
            refreshToken: 'fixture',
            expiresIn: DateTime.utc(2030)));
    app.accountCoordinator = _SavedAccount(AccountContext(
        uid: uid,
        epoch: app.currentAccountGeneration,
        api: other,
        storage: AccountBoxes({'preferences': box}),
        account: record));
    api.identity = Completer();
    unread = LocalUnread(api: api, settings: box);
    expect(unread.unreadMessages('r'), isEmpty);
    api.identity!.complete({'id': 'me'});
    await other.unreadEvents.close();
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

  test('exact acknowledgements retain hidden replies and persist targets',
      () async {
    await unread.observeRooms([unreadRoom(1)]);
    final reply = Message.fromJson(
        {...unreadMessage(2).toJson(), 'parentId': 'old-parent'});
    api.messages = [unreadMessage(3), reply];
    await unread.observeRooms([unreadRoom(3)]);
    unread.acknowledgeRendered('r', [unreadMessage(3)]);
    expect(unread.hasUnread('r'), isTrue);
    // Dynamic access makes the initial RED demonstrate the acknowledgement bug,
    // before introducing the new public accessor.
    expect(
        (unread as dynamic)
            .unreadMessages('r')
            .map((Message m) => m.id)
            .toList(),
        [reply.id]);
    await Future<void>.delayed(Duration.zero);
    unread.dispose();
    unread = LocalUnread(api: api, settings: box);
    await unread.observeRooms([unreadRoom(3)]);
    expect(
        (unread as dynamic).unreadMessages('r').single.parentId, 'old-parent');
  });

  test(
      'observed edits are unread and stale rendered versions cannot clear them',
      () async {
    await unread.observeRooms([unreadRoom(1)]);
    final edited = Message.fromJson({
      ...unreadMessage(1).toJson(),
      'updated': unreadMessage(4).created!.toIso8601String(),
      'text': 'Edited'
    });
    api.messages = [edited];
    await unread.observeRooms([unreadRoom(4)]);
    expect(unread.hasUnread('r'), isTrue);
    unread.acknowledgeRendered('r', [unreadMessage(1)]);
    expect(unread.hasUnread('r'), isTrue);
    unread.acknowledgeRendered('r', [edited]);
    expect(unread.hasUnread('r'), isFalse);
    await unread.observeRooms([unreadRoom(4)], force: true);
    expect(unread.hasUnread('r'), isFalse);
  });

  test(
      'Mercury verifies historical edit IDs via REST and rejects failed or own results',
      () async {
    final roomId = base64Encode(utf8.encode('ciscospark://us/ROOM/room-123'));
    final messageId =
        base64Encode(utf8.encode('ciscospark://us/MESSAGE/message-123'));
    final room = Room.fromJson({...unreadRoom(1).toJson(), 'id': roomId});
    final original = Message.fromJson(
        {...unreadMessage(1).toJson(), 'id': messageId, 'roomId': roomId});
    api.messages = [original];
    await unread.observeRooms([room]);
    final signal = <String, dynamic>{
      'data': {
        'eventType': 'conversation.activity',
        'activity': {
          'verb': 'update',
          'id': messageId,
          'target': {'id': roomId},
          'object': {'content': 'never trust this'}
        }
      }
    };
    api.unreadEvents.add(signal);
    await Future<void>.delayed(Duration.zero);
    expect(unread.hasUnread(roomId), isFalse);
    api.targeted = Message.fromJson({
      ...original.toJson(),
      'personId': 'me',
      'updated': unreadMessage(4).created!.toIso8601String()
    });
    api.unreadEvents.add(signal);
    await Future<void>.delayed(Duration.zero);
    expect(unread.hasUnread(roomId), isFalse);
    api.targeted = Message.fromJson({
      ...original.toJson(),
      'text': 'Verified edit',
      'updated': unreadMessage(4).created!.toIso8601String()
    });
    api.unreadEvents.add(signal);
    await Future<void>.delayed(Duration.zero);
    expect(unread.hasUnread(roomId), isTrue);
    expect((unread as dynamic).unreadMessages(roomId).single.text,
        'Verified edit');
  });

  test('acknowledged messages do not return after version-cache eviction',
      () async {
    await unread.observeRooms([unreadRoom(1)]);
    api.messages = [unreadMessage(2)];
    await unread.observeRooms([unreadRoom(2)]);
    unread.acknowledgeRendered('r', api.messages);
    for (var batch = 0; batch < 22; batch++) {
      final time = 200 + batch * 100;
      api.messages =
          List.generate(99, (i) => unreadMessage(time - i, person: 'me'));
      await unread.observeRooms([unreadRoom(time)]);
    }
    api.messages = [unreadMessage(2)];
    await unread.observeRooms([unreadRoom(2300)], force: true);
    expect(unread.hasUnread('r'), isFalse);
  });

  test('newer visible authoritative version supersedes pending older target',
      () async {
    await unread.observeRooms([unreadRoom(1)]);
    final original = unreadMessage(2);
    api.messages = [original];
    await unread.observeRooms([unreadRoom(2)]);
    final edited = Message.fromJson({
      ...original.toJson(),
      'updated': unreadMessage(4).created!.toIso8601String(),
      'text': 'Newer authoritative version displayed by navigation',
    });
    unread.acknowledgeRendered('r', [edited]);
    expect(unread.hasUnread('r'), isFalse,
        reason:
            'Reading a newer revision also reads its older pending version');
    api.messages = [edited];
    await unread.observeRooms([unreadRoom(4)], force: true);
    expect(unread.hasUnread('r'), isFalse,
        reason: 'The displayed revision must not reappear during REST replay');
    final newest = Message.fromJson({
      ...edited.toJson(),
      'updated': unreadMessage(5).created!.toIso8601String(),
    });
    api.messages = [newest];
    await unread.observeRooms([unreadRoom(5)]);
    expect(unread.hasUnread('r'), isTrue);
    unread.acknowledgeRendered('r', [edited]);
    expect(unread.hasUnread('r'), isTrue,
        reason: 'An older rendered revision must never clear a newer target');
  });

  test('legacy v1 unread watermark reconstructs verified message targets',
      () async {
    final one = unreadMessage(1).created!.microsecondsSinceEpoch;
    final three = unreadMessage(3).created!.microsecondsSinceEpoch;
    await box.put('local-unread-v1:me', {
      'r': {
        'activity': unreadRoom(3).lastActivity,
        'checked': three,
        'incoming': three,
        'read': one,
      }
    });
    api.messages = [unreadMessage(3), unreadMessage(2), unreadMessage(1)];
    await unread.observeRooms([unreadRoom(3)]);
    expect(unread.unreadMessages('r').map((m) => m.id).toList(),
        ['m2-other', 'm3-other']);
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
