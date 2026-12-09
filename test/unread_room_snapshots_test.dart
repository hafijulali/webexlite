@TestOn('vm')
library;

import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:cryptography/dart.dart' show DartSha256;
import 'package:flutter_test/flutter_test.dart';
import 'package:hive_ce/hive.dart';
import 'package:webexlite/core/services/history_storage.dart';
import 'package:webexlite/core/services/unread_room_snapshots.dart';

const _preferences = 'acct_11111111111141118111111111111111_preferences';

String _hash(String value) =>
    base64UrlEncode(const DartSha256().hashSync(utf8.encode(value)).bytes);

String _key(String room) =>
    '${UnreadRoomSnapshots.metadataPrefix}${_hash('person')}:${_hash(room)}';

Map<String, dynamic> _payload(String room, String preview) => {
      'roomId': room,
      'version': 2,
      'activity': null,
      'checked': 1,
      'incoming': 2,
      'read': 1,
      'seen': {'message': 2},
      'unread': {
        'message': {'id': 'message', 'text': preview}
      },
    };

const _firstDate = '2026-12-08T00:00:00Z';
const _secondDate = '2026-12-08T00:01:00Z';

int _version(String date) => DateTime.parse(date).microsecondsSinceEpoch;

Map<String, dynamic> _preview(String id, String date) => {
      'id': id,
      'roomId': 'room',
      'roomType': 'group',
      'personId': 'sender',
      'created': date,
      'text': 'preview $id',
    };

Map<String, dynamic> _exact(Map<String, int> targets,
        {Map<String, int>? seen, int read = 1}) =>
    {
      'version': 2,
      'activity': null,
      'checked': 5,
      'incoming': 6,
      'read': read,
      'seen': seen ?? {},
      'targets': targets,
    };

class _FailedPointerBox extends Fake implements Box<dynamic> {
  _FailedPointerBox(this._box);
  final Box<dynamic> _box;

  @override
  String get name => _box.name;

  @override
  bool get isOpen => _box.isOpen;

  @override
  dynamic get(dynamic key, {dynamic defaultValue}) =>
      _box.get(key, defaultValue: defaultValue);

  @override
  Future<void> put(dynamic key, dynamic value) async =>
      throw StateError('synthetic failed pointer write');
}

void main() {
  late Directory directory;
  late Box<dynamic> preferences;
  late UnreadRoomSnapshots store;

  setUp(() async {
    directory = await Directory.systemTemp.createTemp('unread-segments-');
    Hive.init(directory.path);
    preferences = await Hive.openBox<dynamic>(_preferences);
    store = UnreadRoomSnapshots(HistoryStorage(directory.path));
  });

  tearDown(() async {
    await Hive.close();
    await directory.delete(recursive: true);
  });

  List<File> banks() => directory
      .listSync()
      .whereType<File>()
      .where((file) =>
          file.path.endsWith('.hive') &&
          !file.path.endsWith('/$_preferences.hive'))
      .toList();

  Future<void> publish(String room, String preview) =>
      store.publish(preferences, _key(room), _payload(room, preview),
          hasUnread: true, isCurrent: () => true);

  test('a visible room reopens independently of a damaged unrelated bank',
      () async {
    await publish('visible', 'visible body');
    final visible = banks().single;
    await publish('other', 'unrelated body');
    final damaged = banks().singleWhere((file) => file.path != visible.path);
    final bytes = Uint8List(12)..[0] = 1;
    await damaged.writeAsBytes(bytes);

    final visibleHeader = preferences.get(_key('visible')) as Map;
    expect(UnreadRoomSnapshots.isHeader(visibleHeader, 'visible'), isTrue);
    expect(visibleHeader.values, isNot(contains('visible body')));
    expect(await store.read(_preferences, _key('visible'), visibleHeader),
        _payload('visible', 'visible body'));
    expect(await damaged.readAsBytes(), bytes);

    final foreignHeader = preferences.get(_key('other')) as Map;
    expect(
        await store.read(_preferences, _key('other'), foreignHeader), isNull);
    expect(await damaged.readAsBytes(), bytes);
  });

  test('failed pointer leaves the former exact payload active', () async {
    await publish('room', 'former body');
    final key = _key('room');
    final former = Map.of(preferences.get(key) as Map);

    await expectLater(
        store.publish(
            _FailedPointerBox(preferences), key, _payload('room', 'new body'),
            hasUnread: true, isCurrent: () => true),
        throwsStateError);
    expect(preferences.get(key), former);
    expect(await store.read(_preferences, key, former),
        _payload('room', 'former body'));
    expect(
        UnreadRoomSnapshots.matchesLegacy(
            former, _payload('room', 'former body')),
        isTrue);
    expect(
        UnreadRoomSnapshots.matchesLegacy(
            former, _payload('room', 'different version')),
        isFalse);
  });

  test('repeated updates retain two bounded banks and reject oversize input',
      () async {
    for (var i = 0; i < 8; i++) {
      await publish('room', '$i ${'x' * (128 * 1024)}');
    }
    final key = _key('room');
    final previous = Map.of(preferences.get(key) as Map);
    expect(banks(), hasLength(2));
    expect(banks().map((bank) => bank.lengthSync()),
        everyElement(lessThan(256 * 1024)));
    await expectLater(
        publish('room', 'x' * (1024 * 1024)), throwsA(isA<FormatException>()));
    expect(preferences.get(key), previous);
    expect(await store.read(_preferences, key, previous),
        _payload('room', '7 ${'x' * (128 * 1024)}'));
  });

  test('a torn inactive bank can be rebuilt without touching the active bank',
      () async {
    await publish('room', 'first body');
    await publish('room', 'second body');
    final key = _key('room');
    final previous = Map.of(preferences.get(key) as Map);
    final active = banks()
        .singleWhere((bank) => bank.path.endsWith('_${previous['bank']}.hive'));
    final inactive = banks().singleWhere((bank) => bank.path != active.path);
    final activeBytes = await active.readAsBytes();
    await inactive.writeAsBytes([1, 2, 3]);

    await publish('room', 'third body');

    expect(await active.readAsBytes(), activeBytes);
    expect(await store.read(_preferences, key, previous),
        _payload('room', 'second body'));
    expect(await store.read(_preferences, key, preferences.get(key) as Map),
        _payload('room', 'third body'));
  });

  test('oversized compact metadata never replaces a committed pointer',
      () async {
    await publish('room', 'former body');
    final key = _key('room');
    final previous = Map.of(preferences.get(key) as Map);
    await expectLater(
        store.publish(preferences, key, _payload('room', 'new body'),
            hasUnread: true,
            exact: {'bad': 'x' * (128 * 1024)},
            isCurrent: () => true),
        throwsA(isA<UnreadSnapshotLimit>()));
    expect(preferences.get(key), previous);
    expect(banks(), hasLength(1));
  });

  test('portable snapshot exports the latest exact value and preserves v2 disk',
      () async {
    final key = _key('room');
    final legacyKey = key.replaceFirst('local-unread-v3:', 'local-unread-v2:');
    final former = _payload('room', 'legacy body');
    await preferences.put(legacyKey, former);
    await publish('room', 'current body');

    final portable = await store.portableSnapshot(
        _preferences, preferences.toMap(), HistorySnapshotBudget());
    expect(portable, {legacyKey: _payload('room', 'current body')});
    expect(preferences.get(legacyKey), former);
    expect(preferences.containsKey(key), isTrue);
  });

  test('portable fallback accepts only the exact retained legacy revision',
      () async {
    final key = _key('room');
    final legacyKey = key.replaceFirst('local-unread-v3:', 'local-unread-v2:');
    await publish('room', 'exact body');
    final damaged = banks().single;
    await damaged.writeAsBytes([1, 2, 3]);
    await preferences.put(legacyKey, _payload('room', 'other body'));
    await expectLater(
        store.portableSnapshot(
            _preferences, preferences.toMap(), HistorySnapshotBudget()),
        throwsA(isA<FormatException>()));
    await preferences.put(legacyKey, _payload('room', 'exact body'));

    final portable = await store.portableSnapshot(
        _preferences, preferences.toMap(), HistorySnapshotBudget());
    expect(portable, {legacyKey: _payload('room', 'exact body')});
    expect(await damaged.readAsBytes(), [1, 2, 3]);
  });

  test('metadata-only acknowledgement works with an unreadable bank', () async {
    final key = _key('room');
    final initial = _exact({'first': _version(_firstDate)});
    await store.publish(
        preferences,
        key,
        {
          ..._payload('room', 'former body'),
          'unread': {'first': _preview('first', _firstDate)},
        },
        hasUnread: true,
        exact: initial,
        isCurrent: () => true);
    final before = Map.of(preferences.get(key) as Map);
    final damaged = banks().single;
    await damaged.writeAsBytes([1, 2, 3]);
    final acknowledged =
        _exact({}, seen: {'first': _version(_firstDate)}, read: 5);

    expect(
        await store.updateExact(preferences, key, acknowledged,
            isCurrent: () => true),
        isTrue);
    final current = preferences.get(key) as Map;
    expect(current['bank'], before['bank']);
    expect(current['revision'], before['revision']);
    expect(current['hasUnread'], isFalse);
    expect(current['exact'], acknowledged);
    expect(await damaged.readAsBytes(), [1, 2, 3]);
    const v2 = 'local-unread-v2:';
    final legacyKey = key.replaceFirst(UnreadRoomSnapshots.metadataPrefix, v2);
    final portable = await store.portableSnapshot(
        _preferences, preferences.toMap(), HistorySnapshotBudget());
    expect(portable[legacyKey], {
      'roomId': 'room',
      'version': 2,
      'activity': null,
      'checked': 5,
      'incoming': 6,
      'read': 5,
      'seen': {'first': _version(_firstDate)},
      'unread': {},
    });
  });

  test('portable metadata overlays preserve only exact pending previews',
      () async {
    final key = _key('room');
    final first = _version(_firstDate);
    final second = _version(_secondDate);
    final raw = {
      ..._payload('room', 'former body'),
      'unread': {
        'first': _preview('first', _firstDate),
        'second': _preview('second', _secondDate),
      },
    };
    await store.publish(preferences, key, raw,
        hasUnread: true,
        exact: _exact({'first': first, 'second': second}),
        isCurrent: () => true);
    final before = Map.of(preferences.get(key) as Map);

    expect(
        await store.updateExact(preferences, key, _exact({'second': first}),
            isCurrent: () => true),
        isFalse);
    expect(
        await store.updateExact(preferences, key, _exact({'new': second}),
            isCurrent: () => true),
        isFalse);
    expect(preferences.get(key), before);

    final retained = _exact({'second': second}, seen: {'first': first});
    expect(
        await store.updateExact(preferences, key, retained,
            isCurrent: () => true),
        isTrue);
    final current = preferences.get(key) as Map;
    expect(current['revision'], before['revision']);
    expect(current['bank'], before['bank']);
    expect(await store.read(_preferences, key, current), raw);
    final portable = await store.portableSnapshot(
        _preferences, preferences.toMap(), HistorySnapshotBudget());
    final legacyKey = key.replaceFirst(
        UnreadRoomSnapshots.metadataPrefix, 'local-unread-v2:');
    expect(portable[legacyKey], {
      'roomId': 'room',
      'version': 2,
      'activity': null,
      'checked': 5,
      'incoming': 6,
      'read': 1,
      'seen': {'first': first},
      'unread': {'second': _preview('second', _secondDate)},
    });

    await banks().single.writeAsBytes([1, 2, 3]);
    await preferences.put(legacyKey, {
      ...raw,
      'unread': {'second': _preview('second', _firstDate)},
    });
    await expectLater(
        store.portableSnapshot(
            _preferences, preferences.toMap(), HistorySnapshotBudget()),
        throwsA(isA<FormatException>()));
    await preferences.put(legacyKey, raw);
    final fromExactLegacy = await store.portableSnapshot(
        _preferences, preferences.toMap(), HistorySnapshotBudget());
    expect(fromExactLegacy, portable);
  });
}
