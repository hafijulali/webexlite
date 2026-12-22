import 'dart:async';
import 'dart:collection';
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
import 'package:webexlite/core/services/history_storage.dart';
import 'package:webexlite/core/services/unread_room_snapshots.dart';
import 'package:webexlite/init.dart' as app;

class _ObservedUnreadSnapshots extends UnreadRoomSnapshots {
  _ObservedUnreadSnapshots(super.history);

  final reads = <String>[];
  bool unavailable = false;
  Completer<Map?>? pendingRead;

  @override
  Future<Map?> read(String preferencesName, String key, Map header) {
    reads.add(header['roomId'] as String);
    return pendingRead?.future ??
        (unavailable
            ? Future.value()
            : super.read(preferencesName, key, header));
  }
}

class _SavedAccount extends Fake implements AccountCoordinator {
  _SavedAccount(this.currentContext);
  @override
  final AccountContext currentContext;
  @override
  String get activeUid => currentContext.uid;
  @override
  bool get pendingCredentialRecovery => false;
}

class _TrackingSettings extends Fake implements Box<dynamic> {
  _TrackingSettings(this.box);

  final Box<dynamic> box;
  final reads = <dynamic>[];
  int keyScans = 0;
  int textReads = 0;

  @override
  Iterable<dynamic> get keys {
    keyScans++;
    return box.keys;
  }

  @override
  dynamic get(dynamic key, {dynamic defaultValue}) {
    reads.add(key);
    final value = box.get(key, defaultValue: defaultValue);
    if (value is Map && value['unread'] is Map) {
      return {
        ...value,
        'unread': (value['unread'] as Map).map(
          (id, message) => MapEntry(
            id,
            _TrackingMessage(message as Map, () => textReads++),
          ),
        ),
      };
    }
    return value;
  }
}

class _TrackingMessage extends MapBase<dynamic, dynamic> {
  _TrackingMessage(this.json, this.onTextRead);

  final Map json;
  final void Function() onTextRead;

  @override
  dynamic operator [](Object? key) {
    if (key == 'text') onTextRead();
    return json[key];
  }

  @override
  Iterable<dynamic> get keys => json.keys;

  @override
  void operator []=(dynamic key, dynamic value) =>
      throw UnsupportedError('read-only fixture');

  @override
  dynamic remove(Object? key) => throw UnsupportedError('read-only fixture');

  @override
  void clear() => throw UnsupportedError('read-only fixture');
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
Room unreadRoom(int minute, {String title = 'Space', String id = 'r'}) => Room(
    id: id,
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

  Map storedRoom(String roomId) => box.values
      .whereType<Map>()
      .singleWhere((value) => value['roomId'] == roomId);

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

  test('saved account reads only requested unread data without online identity',
      () async {
    await unread.observeRooms([unreadRoom(1)]);
    api.messages.insert(0, unreadMessage(2));
    await unread.observeRooms([unreadRoom(2)]);
    expect(unread.hasUnread('r'), isTrue);
    final firstRoomKey = box.keys.single;
    const otherRoom = 'another';
    api.messages = [unreadMessage(1, room: otherRoom)];
    await unread.observeRooms([unreadRoom(1, id: otherRoom)]);
    api.messages.insert(0, unreadMessage(2, room: otherRoom));
    await unread.observeRooms([unreadRoom(2, id: otherRoom)]);
    await box.put('local-unread-v1:me', {'r': storedRoom('r')});
    unread.dispose();
    final settings = _TrackingSettings(box);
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
      storage: AccountBoxes({'preferences': settings}),
      account: record,
    ));
    api.identity = Completer();
    unread = LocalUnread(api: api, settings: settings);
    await unread.observeRooms([]);
    expect(settings.keyScans, 0);
    expect(settings.reads, isEmpty);
    expect(unread.hasUnread('r'), isTrue);
    expect(settings.reads, [firstRoomKey]);
    expect(settings.textReads, 0);
    final previews = unread.unreadPreviews('r');
    expect(previews.length, 1);
    expect(settings.textReads, 0);
    expect(previews.elementAt(0)?.text, 'Message 2');
    expect(settings.textReads, 1);
    expect(settings.reads, hasLength(1));
    api.identity!.complete({'id': 'me'});
  });

  test('native unread badges and unchanged verification use exact metadata',
      () async {
    unread.dispose();
    const uid = '11111111-1111-4111-8111-111111111111';
    box = await Hive.openBox<dynamic>(
        AccountStorage.namespace(uid, 'preferences'));
    unread = LocalUnread(api: api, settings: box);
    await unread.observeRooms([unreadRoom(1)]);
    final oldKey = box.keys.single;
    final oldValue = box.get(oldKey);
    unread.dispose();

    final snapshots = _ObservedUnreadSnapshots(HistoryStorage(directory.path));
    unread = LocalUnread(api: api, settings: box, snapshots: snapshots);
    api.messages.insert(0, unreadMessage(2));
    await unread.observeRooms([unreadRoom(2)]);
    final key = box.keys.singleWhere((key) =>
        key is String && key.startsWith(UnreadRoomSnapshots.metadataPrefix));
    final header = box.get(key) as Map;
    expect(header['hasUnread'], isTrue);
    expect((header['exact'] as Map)['unread'], isNull);
    expect(header.toString(), isNot(contains('Message 2')));
    expect(box.get(oldKey), oldValue);
    unread.dispose();
    await box.close();
    box = await Hive.openBox<dynamic>(
        AccountStorage.namespace(uid, 'preferences'));

    unread = LocalUnread(api: api, settings: box, snapshots: snapshots);
    await unread.observeRooms([]);
    expect(unread.hasUnread('r'), isTrue);
    await unread.observeRooms([unreadRoom(2)], force: true);
    expect(snapshots.reads, isEmpty);
    await unread.prepareUnreadMessages('r');
    expect(unread.unreadMessages('r').single.text, 'Message 2');
    expect(snapshots.reads, ['r']);
    unread.markRoomRead('r');
    expect(unread.hasUnread('r'), isFalse);
    await unread.observeRooms([unreadRoom(2)], force: true);
    expect((box.get(key) as Map)['hasUnread'], isFalse);
    expect(box.get(oldKey), oldValue);
  });

  test('a hidden room watermark publishes without reading its preview bank',
      () async {
    unread.dispose();
    const uid = '11111111-1111-4111-8111-111111111111';
    final name = AccountStorage.namespace(uid, 'preferences');
    box = await Hive.openBox<dynamic>(name);
    final snapshots = _ObservedUnreadSnapshots(HistoryStorage(directory.path));
    unread = LocalUnread(api: api, settings: box, snapshots: snapshots);
    for (final room in ['selected', 'hidden']) {
      api.messages = [unreadMessage(1, room: room)];
      await unread.observeRooms([unreadRoom(1, id: room)]);
      api.messages.insert(0, unreadMessage(2, room: room));
      await unread.observeRooms([unreadRoom(2, id: room)]);
    }

    Map header(String room) => box.values
        .whereType<Map>()
        .singleWhere((value) => value['roomId'] == room);
    final before = header('hidden');
    unread.dispose();
    await box.close();
    box = await Hive.openBox<dynamic>(name);
    unread = LocalUnread(api: api, settings: box, snapshots: snapshots);
    await unread.observeRooms([]);
    api.messages = [
      unreadMessage(3, person: 'me', room: 'hidden'),
      unreadMessage(2, room: 'hidden'),
    ];
    await unread.observeRooms([unreadRoom(3, id: 'hidden')], force: true);
    expect(snapshots.reads, isEmpty);
    final after = header('hidden');
    expect(after['bank'], before['bank']);
    expect(after['revision'], before['revision']);
    expect((after['exact'] as Map)['activity'], unreadRoom(3).lastActivity);
    expect((after['exact'] as Map)['checked'],
        unreadMessage(3).created!.microsecondsSinceEpoch);
    expect((after['exact'] as Map)['targets'],
        (before['exact'] as Map)['targets']);

    unread.dispose();
    await box.close();
    box = await Hive.openBox<dynamic>(name);
    unread = LocalUnread(api: api, settings: box, snapshots: snapshots);
    await unread.observeRooms([]);
    expect(header('hidden'), after);
    expect(snapshots.reads, isEmpty);

    await unread.prepareUnreadMessages('selected');
    expect(snapshots.reads, ['selected']);
    expect(unread.unreadPreviews('selected').elementAt(0)?.roomId, 'selected');
    expect(unread.hasUnread('hidden'), isTrue);
    expect(snapshots.reads, ['selected']);
  });

  test('an oversized valid update leaves a durable warning until recovery',
      () async {
    unread.dispose();
    const uid = '11111111-1111-4111-8111-111111111111';
    final name = AccountStorage.namespace(uid, 'preferences');
    box = await Hive.openBox<dynamic>(name);
    final snapshots = _ObservedUnreadSnapshots(HistoryStorage(directory.path));
    unread = LocalUnread(api: api, settings: box, snapshots: snapshots);
    await unread.observeRooms([unreadRoom(1)]);
    Map snapshot() => box.values
        .whereType<Map>()
        .singleWhere((value) => value['version'] == 3);
    final committed = snapshot();
    final oversized = Message.fromJson({
      ...unreadMessage(2).toJson(),
      'text': 'x' * UnreadRoomSnapshots.maxSegmentBytes,
    });
    api.messages.insert(0, oversized);
    await unread.observeRooms([unreadRoom(2)]);
    expect(unread.hasUnread('r'), isTrue);
    expect(unread.persistenceWarning('r'), contains('storage limit'));
    expect(snapshot(), committed);

    unread.dispose();
    await box.close();
    box = await Hive.openBox<dynamic>(name);
    unread = LocalUnread(api: api, settings: box, snapshots: snapshots);
    await unread.observeRooms([]);
    expect(unread.hasUnread('r'), isFalse);
    expect(unread.persistenceWarning('r'), contains('last saved state'));
    // The same server message now fits. An explicit retry can publish it.
    api.messages[0] = Message.fromJson({
      ...unreadMessage(2).toJson(),
      'updated': DateTime.utc(2026, 11, 29, 0, 3).toIso8601String(),
    });
    await unread.retryPersistence('r');
    expect(unread.hasUnread('r'), isTrue);
    expect(unread.persistenceWarning('r'), isNull);
    expect(snapshot()['revision'], isNot(committed['revision']));
  });

  test('unavailable native previews fall back only to the exact old version',
      () async {
    unread.dispose();
    const uid = '11111111-1111-4111-8111-111111111111';
    box = await Hive.openBox<dynamic>(
        AccountStorage.namespace(uid, 'preferences'));
    unread = LocalUnread(api: api, settings: box);
    await unread.observeRooms([unreadRoom(1)]);
    final earlier = unreadMessage(2);
    api.messages.insert(0, earlier);
    await unread.observeRooms([unreadRoom(2)]);
    unread.dispose();

    final snapshots = _ObservedUnreadSnapshots(HistoryStorage(directory.path));
    void reopen() {
      unread.dispose();
      unread = LocalUnread(api: api, settings: box, snapshots: snapshots);
    }

    reopen();
    api.messages.insert(0, unreadMessage(3, person: 'me'));
    await unread.observeRooms([unreadRoom(3)]);
    reopen();
    await unread.observeRooms([]);
    snapshots.unavailable = true;
    expect(unread.hasUnread('r'), isTrue);
    await unread.prepareUnreadMessages('r');
    expect(unread.unreadMessages('r').single.text, earlier.text);

    snapshots.unavailable = false;
    api.messages[1] = Message.fromJson({
      ...earlier.toJson(),
      'text': 'edited preview',
      'updated': DateTime.utc(2026, 11, 29, 0, 4).toIso8601String(),
    });
    await unread.observeRooms([unreadRoom(4)], force: true);
    reopen();
    await unread.observeRooms([]);
    snapshots.unavailable = true;
    await unread.prepareUnreadMessages('r');
    expect(unread.hasUnread('r'), isTrue);
    expect(unread.unreadMessages('r'), isEmpty);
    unread.acknowledgeRendered('r', [earlier]);
    expect(unread.hasUnread('r'), isTrue);

    final header = box.values
        .whereType<Map>()
        .singleWhere((value) => value['version'] == 3);
    snapshots.unavailable = false;
    final key = box.keys.singleWhere((key) =>
            key is String && key.startsWith(UnreadRoomSnapshots.metadataPrefix))
        as String;
    final detail = await snapshots.read(box.name, key, header);
    snapshots.pendingRead = Completer<Map?>();
    final pending = unread.prepareUnreadMessages('r');
    app.currentAccountGeneration++;
    snapshots.pendingRead!.complete(detail);
    await pending;
    expect(unread.hasUnread('r'), isFalse);
    expect(unread.unreadMessages('r'), isEmpty);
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
    expect(box.containsKey('local-unread-v1:me'), isTrue);
  });

  test('unchanged forced unread verification does not append another snapshot',
      () async {
    await unread.observeRooms([unreadRoom(1)]);
    final writes = <BoxEvent>[];
    final subscription = box.watch().listen(writes.add);
    addTearDown(subscription.cancel);
    final requests = api.requests;
    await unread.observeRooms([unreadRoom(1)], force: true);
    expect(api.requests, greaterThan(requests));
    expect(writes, isEmpty);
  });

  test('routine updates persist only the changed room across reopen', () async {
    const secondRoom = 'second';
    await unread.observeRooms([unreadRoom(1)]);
    api.messages = [unreadMessage(1, room: secondRoom)];
    await unread.observeRooms([unreadRoom(1, id: secondRoom)]);
    final writes = <BoxEvent>[];
    final subscription = box.watch().listen(writes.add);
    addTearDown(subscription.cancel);

    api.messages = [unreadMessage(2)];
    await unread.observeRooms([unreadRoom(2)]);
    expect(writes.map((event) => (event.value as Map)['roomId']), ['r']);
    expect(storedRoom(secondRoom)['unread'], isEmpty);
    expect(box.containsKey('local-unread-v1:me'), isFalse);

    unread.dispose();
    await subscription.cancel();
    await box.close();
    box = await Hive.openBox<dynamic>('settings');
    unread = LocalUnread(api: api, settings: box);
    await unread.observeRooms([]);
    expect(unread.unreadMessages('r').map((m) => m.id), ['m2-other']);
    expect(unread.hasUnread(secondRoom), isFalse);
  });

  test(
      'legacy lookup leaves the snapshot intact and respects newer room records',
      () async {
    const legacyKey = 'local-unread-v1:me';
    const secondRoom = 'second';
    const thirdRoom = 'third';
    final legacyRoom = {
      'activity': unreadRoom(3).lastActivity,
      'checked': unreadMessage(3).created!.microsecondsSinceEpoch,
      'incoming': unreadMessage(3).created!.microsecondsSinceEpoch,
      'read': unreadMessage(1).created!.microsecondsSinceEpoch,
      'version': 2,
      'unread': {
        unreadMessage(3).id: unreadMessage(3).toJson(),
      },
    };
    Map<String, dynamic> legacyFor(String room) => {
          ...legacyRoom,
          'unread': {
            unreadMessage(3, room: room).id:
                unreadMessage(3, room: room).toJson(),
          }
        };
    await unread.observeRooms([unreadRoom(1)]);
    await box.put(legacyKey, {
      'r': legacyRoom,
      secondRoom: legacyFor(secondRoom),
      thirdRoom: legacyFor(thirdRoom),
    });
    await box.put('local-unread-v1:another-account', {'r': legacyRoom});

    unread.dispose();
    unread = LocalUnread(api: api, settings: box);
    await unread.observeRooms([unreadRoom(1)]);
    expect(unread.hasUnread('r'), isFalse,
        reason: 'A room record takes precedence over an interrupted snapshot');
    expect(box.values.whereType<Map>().map((room) => room['roomId']),
        isNot(contains(secondRoom)));
    expect(unread.hasUnread(secondRoom), isTrue);
    api.messages = [unreadMessage(3, room: secondRoom)];
    await unread.observeRooms([unreadRoom(3, id: secondRoom)]);
    expect(storedRoom(secondRoom)['unread'], isNotEmpty);
    expect(box.containsKey(legacyKey), isTrue,
        reason: 'Unrequested rooms still depend on the aggregate snapshot');
    expect(box.values.whereType<Map>().map((room) => room['roomId']),
        isNot(contains(thirdRoom)));

    unread.dispose();
    await box.close();
    box = await Hive.openBox<dynamic>('settings');
    unread = LocalUnread(api: api, settings: box);
    api.messages = [unreadMessage(1)];
    await unread.observeRooms([unreadRoom(1)]);
    expect(unread.hasUnread('r'), isFalse);
    expect(unread.hasUnread(secondRoom), isTrue);
    api.messages = [unreadMessage(3, room: thirdRoom)];
    await unread.observeRooms([unreadRoom(3, id: thirdRoom)]);
    expect(unread.hasUnread(thirdRoom), isTrue);
    expect(storedRoom(thirdRoom)['unread'], isNotEmpty);
    expect(box.containsKey(legacyKey), isTrue);
    expect(box.containsKey('local-unread-v1:another-account'), isTrue);
  });

  test('a legacy unread lookup leaves the saved snapshot unchanged', () async {
    const legacyKey = 'local-unread-v1:me';
    final latest = unreadMessage(1).created!.microsecondsSinceEpoch;
    final legacy = {
      'r': {'checked': latest, 'incoming': latest, 'read': latest},
      'unreadable': {'checked': 'invalid'},
    };
    await box.put(legacyKey, legacy);
    await unread.observeRooms([]);

    expect(unread.hasUnread('r'), isFalse);
    expect(box.values.whereType<Map>().map((room) => room['roomId']),
        isNot(contains('r')));
    expect(box.get(legacyKey), legacy);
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
    expect(storedRoom('r')['checked'],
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
      final baseline = storedRoom('r');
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
      expect(storedRoom('r'), baseline,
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
