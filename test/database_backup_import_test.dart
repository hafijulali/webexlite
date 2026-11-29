import 'dart:async';
import 'dart:convert';
import 'dart:typed_data';

import 'package:archive/archive.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:hive_ce/hive.dart';
import 'package:webexlite/core/services/database_backup_import.dart';

Uint8List _zip(Object boxes, {String name = 'database.json', String? raw}) {
  final json = raw ??
      jsonEncode({
        'format': 'webexlite-database',
        'version': 1,
        'createdAt': '2026-11-29T00:00:00.000Z',
        'boxes': boxes,
      });
  return Uint8List.fromList(ZipEncoder().encode(
    Archive()..addFile(ArchiveFile.string(name, json)),
  ));
}

List<Object?> _s(String value) => ['string', value];

class _Box extends Fake implements Box<dynamic> {
  _Box(this.label, this.events, [Map<dynamic, dynamic>? initial]) {
    data.addAll(initial ?? {});
  }
  final String label;
  final List<String> events;
  final data = <dynamic, dynamic>{};
  bool open = true;
  String? failOnce;
  bool failAlways = false;
  Future<void> Function(String)? before;
  void Function(String)? after;
  @override
  bool get isOpen => open;
  @override
  Map<dynamic, dynamic> toMap() => Map.of(data);
  @override
  dynamic get(dynamic key, {dynamic defaultValue}) => data[key] ?? defaultValue;
  Future<void> _operation(String operation) async {
    events.add('$label:$operation');
    await before?.call(operation);
    if (failAlways || failOnce == operation) {
      failOnce = null;
      throw StateError('disk failure');
    }
  }

  @override
  Future<int> clear() async {
    await _operation('clear');
    final count = data.length;
    data.clear();
    after?.call('clear');
    return count;
  }

  @override
  Future<void> putAll(Map<dynamic, dynamic> entries) async {
    await _operation('putAll');
    data.addAll(entries);
    after?.call('putAll');
  }

  @override
  Future<void> put(dynamic key, dynamic value) async {
    await _operation('put:$key');
    data[key] = value;
  }

  @override
  Future<void> flush() async {
    await _operation('flush');
    after?.call('flush');
  }
}

void main() {
  group('ZIP decode', () {
    final importer = DatabaseBackupImporter();
    test('decodes the independently specified tagged values losslessly', () {
      final values = [
        ['null'],
        ['bool', true],
        ['int', '9223372036854775807'],
        ['double', '-0.0'],
        ['string', 'hello'],
        ['bytes', 'AAH/'],
        ['date', '0', true],
        [
          'list',
          [
            ['int', '-4'],
            ['bool', false]
          ]
        ],
        [
          'map',
          [
            [
              ['int', '1'],
              ['string', 'one']
            ]
          ]
        ],
        [
          'int32list',
          [
            ['int', '-2'],
            ['int', '3']
          ]
        ],
        [
          'int64list',
          [
            ['int', '9223372036854775807']
          ]
        ],
        [
          'float32list',
          [
            ['double', '1.5']
          ]
        ],
        [
          'float64list',
          [
            ['double', 'NaN'],
            ['double', 'Infinity'],
            ['double', '-Infinity']
          ]
        ],
      ];
      final decoded = importer.decode(_zip({
        'settings': [
          for (var i = 0; i < values.length; i++)
            [
              ['int', '$i'],
              values[i]
            ],
        ]
      }))['settings']!;
      expect(decoded[0], isNull);
      expect(decoded[1], true);
      expect(decoded[2], 9223372036854775807);
      expect((decoded[3] as double).isNegative, isTrue);
      expect(decoded[4], 'hello');
      expect(decoded[5], isA<Uint8List>());
      expect(decoded[5], [0, 1, 255]);
      expect(decoded[6], DateTime.fromMicrosecondsSinceEpoch(0, isUtc: true));
      expect(decoded[7], [-4, false]);
      expect(decoded[8], {1: 'one'});
      expect(decoded[9], isA<Int32List>());
      expect(decoded[9], [-2, 3]);
      expect(decoded[10], isA<Int64List>());
      expect(decoded[10], [9223372036854775807]);
      expect(decoded[11], isA<Float32List>());
      expect(decoded[11], [1.5]);
      expect(decoded[12], isA<Float64List>());
      final doubles = decoded[12] as Float64List;
      expect(doubles[0].isNaN, isTrue);
      expect(doubles.sublist(1), [double.infinity, double.negativeInfinity]);
    });
    test(
        'preserves DateTime epoch and UTC/local flag independently of timezone',
        () {
      const epoch = 1234567890123456;
      final decoded = importer.decode(_zip({
        'settings': [
          [
            _s('utc'),
            ['date', '$epoch', true]
          ],
          [
            _s('local'),
            ['date', '$epoch', false]
          ],
        ]
      }))['settings']!;
      final utc = decoded['utc'] as DateTime;
      final local = decoded['local'] as DateTime;
      expect(utc.microsecondsSinceEpoch, epoch);
      expect(local.microsecondsSinceEpoch, epoch);
      expect(utc.isUtc, isTrue);
      expect(local.isUtc, isFalse);
    });
    for (final name in [
      '../database.json',
      '/database.json',
      'dir/database.json',
      'database.json\\',
      'other.json'
    ]) {
      test('rejects unexpected path $name', () {
        expect(
            () => importer.decode(_zip({}, name: name)), throwsFormatException);
      });
    }
    test('rejects an extra ZIP member', () {
      final zip = Archive()
        ..addFile(ArchiveFile.string('database.json', '{}'))
        ..addFile(ArchiveFile.string('extra.txt', 'secret'));
      expect(
          () => importer.decode(Uint8List.fromList(ZipEncoder().encode(zip))),
          throwsFormatException);
    });
    test('rejects duplicate central-directory members', () {
      final zip = _zip({});
      final data = ByteData.sublistView(zip);
      final end = zip.length - 22;
      final start = data.getUint32(end + 16, Endian.little);
      final directory = zip.sublist(start, end);
      final duplicate = Uint8List.fromList([
        ...zip.sublist(0, end),
        ...directory,
        ...zip.sublist(end),
      ]);
      final updated = ByteData.sublistView(duplicate);
      final updatedEnd = duplicate.length - 22;
      updated.setUint16(updatedEnd + 8, 2, Endian.little);
      updated.setUint16(updatedEnd + 10, 2, Endian.little);
      updated.setUint32(updatedEnd + 12, directory.length * 2, Endian.little);
      expect(() => importer.decode(duplicate), throwsFormatException);
    });
    test('rejects corrupt ZIP and CRC', () {
      expect(() => importer.decode(Uint8List.fromList([1, 2, 3])),
          throwsFormatException);
      final zip = _zip({});
      final bytes = ByteData.sublistView(zip);
      for (var i = 0; i < zip.length - 4; i++) {
        if (bytes.getUint32(i, Endian.little) == 0x02014b50) {
          bytes.setUint32(i + 16, 123, Endian.little);
          break;
        }
      }
      expect(() => importer.decode(zip), throwsFormatException);
    });
    test('rejects symlinks before reading their content', () {
      // Keep the payload valid JSON: rejection must be due to the link mode,
      // not an unrelated parse error. ZipEncoder ignores symbolicLink itself.
      final zip = _zip({});
      final bytes = ByteData.sublistView(zip);
      for (var i = 0; i < zip.length - 4; i++) {
        if (bytes.getUint32(i, Endian.little) == 0x02014b50) {
          bytes.setUint16(i + 4, 0x0314, Endian.little);
          bytes.setUint32(i + 38, 0xa1ff << 16, Endian.little);
          break;
        }
      }
      expect(() => importer.decode(zip), throwsFormatException);
    });
    test('rejects declared expanded sizes above the limit', () {
      final zip = _zip({});
      final bytes = ByteData.sublistView(zip);
      for (var i = 0; i < zip.length - 4; i++) {
        if (bytes.getUint32(i, Endian.little) == 0x02014b50) {
          bytes.setUint32(i + 24, 256 * 1024 * 1024 + 1, Endian.little);
          break;
        }
      }
      expect(() => importer.decode(zip), throwsFormatException);
    });
    test('rejects DEFLATE content larger than its declared size', () {
      final zip = _zip({
        'settings': [
          [_s('key'), _s('x' * 4096)]
        ]
      });
      final bytes = ByteData.sublistView(zip);
      for (var i = 0; i < zip.length - 4; i++) {
        if (bytes.getUint32(i, Endian.little) == 0x02014b50) {
          bytes.setUint32(i + 24, 1, Endian.little);
          break;
        }
      }
      expect(() => importer.decode(zip), throwsFormatException);
    });
    test('rejects input above the compressed size limit', () {
      expect(() => importer.decode(Uint8List(64 * 1024 * 1024 + 1)),
          throwsFormatException);
    });
    for (final raw in [
      '{}',
      '{"format":"other","version":1,"createdAt":"2026-01-01T00:00:00Z","boxes":{}}',
      '{"format":"webexlite-database","version":2,"createdAt":"2026-01-01T00:00:00Z","boxes":{}}',
      '{"format":"webexlite-database","version":1,"createdAt":"invalid","boxes":{}}',
      '{"format":"webexlite-database","version":1,"createdAt":"2026-01-01T00:00:00Z","boxes":{"settings":[],"settings":[]}}',
    ]) {
      test('rejects malformed envelope ${raw.length}', () {
        expect(
            () => importer.decode(_zip({}, raw: raw)), throwsFormatException);
      });
    }
    final badValues = <Object>[
      ['unknown', 1],
      ['null', 1],
      ['int', '1.1'],
      ['bool', 1],
      ['bytes', '?'],
      ['date', 'invalid'],
      ['date', '2026-01-02T03:04:05.000'],
      ['date', '00', true],
      ['date', '0', 'true'],
      ['double', 'oops'],
      [
        'int32list',
        [
          ['int', '2147483648']
        ]
      ],
      [
        'map',
        [
          [_s('same'), _s('a')],
          [_s('same'), _s('b')]
        ]
      ],
    ];
    for (var i = 0; i < badValues.length; i++) {
      test('rejects malformed tagged value $i', () {
        expect(
            () => importer.decode(_zip({
                  'settings': [
                    [_s('key'), badValues[i]]
                  ]
                })),
            throwsFormatException);
      });
    }
    test('rejects invalid boxes, invalid Hive keys and duplicate entries', () {
      for (final boxes in [
        {'bad/name': []},
        {'Settings': [], 'settings': []},
        {
          'settings': [
            [
              ['int', '-1'],
              _s('x')
            ]
          ]
        },
        {
          'settings': [
            [
              ['bool', true],
              _s('x')
            ]
          ]
        },
        {
          'settings': [
            [_s('x'), _s('one')],
            [_s('x'), _s('two')]
          ]
        },
      ]) {
        expect(() => importer.decode(_zip(boxes)), throwsFormatException);
      }
    });
    test('rejects Hive keys outside on-disk integer and UTF-8 bounds', () {
      for (final key in [
        ['int', '4294967296'],
        _s('x' * 256),
        _s('é' * 128),
      ]) {
        expect(
            () => importer.decode(_zip({
                  'settings': [
                    [key, _s('value')]
                  ]
                })),
            throwsFormatException);
      }
    });
    test('rejects more than 100 nested data levels', () {
      Object value = _s('leaf');
      for (var i = 0; i < 101; i++) {
        value = [
          'list',
          [value]
        ];
      }
      expect(
          () => importer.decode(_zip({
                'settings': [
                  [_s('key'), value]
                ]
              })),
          throwsFormatException);
    });
  });

  group('restore', () {
    late DatabaseBackupImporter importer;
    late List<String> events;
    late _Box settings;
    late _Box messages;
    late Map<String, Box<dynamic>> boxes;
    const token = 'token';
    Map<String, Map<dynamic, dynamic>> snapshot() => {
          'settings': {
            'theme': 'dark',
            token: 'imported-token',
            'oauth_pending_login': 'stale',
            'code_verifier': 'stale'
          },
          'messages': {1: 'imported-message'},
        };
    Future<void> restore(Map<String, Map<dynamic, dynamic>> data) => importer
        .restore(data, boxes, settingsBoxName: 'settings', tokenKey: token);
    setUp(() {
      importer = DatabaseBackupImporter();
      events = [];
      settings = _Box('settings', events,
          {'old': 'setting', 'oauth_pending_login': 'original'});
      messages = _Box('messages', events, {9: 'old-message'});
      boxes = {'settings': settings, 'messages': messages};
    });
    test('fully replaces boxes and publishes token after all other flushes',
        () async {
      await restore(snapshot());
      expect(messages.data, {1: 'imported-message'});
      expect(settings.data, {'theme': 'dark', token: 'imported-token'});
      expect(events.indexOf('messages:clear'),
          lessThan(events.indexOf('settings:clear')));
      expect(events.indexOf('messages:flush'),
          lessThan(events.indexOf('settings:put:token')));
      expect(events.indexOf('settings:flush'),
          lessThan(events.indexOf('settings:put:token')));
      expect(events.last, 'settings:flush');
    });
    test('refresh callback observes flushed replacements before the token',
        () async {
      var calls = 0;
      Map<dynamic, dynamic>? observedSettings;
      Map<dynamic, dynamic>? observedMessages;
      await importer.restore(snapshot(), boxes,
          settingsBoxName: 'settings', tokenKey: token, beforeTokenPublish: () {
        calls++;
        observedSettings = Map.of(settings.data);
        observedMessages = Map.of(messages.data);
        events.add('refresh');
      });
      expect(calls, 1);
      expect(observedSettings, {'theme': 'dark'});
      expect(observedMessages, {1: 'imported-message'});
      expect(events.indexOf('refresh'),
          greaterThan(events.indexOf('settings:flush')));
      expect(events.indexOf('refresh'),
          lessThan(events.indexOf('settings:put:token')));
    });
    test('refresh callback failure rolls back without publishing a token',
        () async {
      await expectLater(
          importer.restore(snapshot(), boxes,
              settingsBoxName: 'settings',
              tokenKey: token, beforeTokenPublish: () {
            throw StateError('refresh failed');
          }),
          throwsStateError);
      expect(messages.data, {9: 'old-message'});
      expect(
          settings.data, {'old': 'setting', 'oauth_pending_login': 'original'});
      expect(events, isNot(contains('settings:put:token')));
    });
    test('rechecks signed-out state after the refresh callback', () async {
      await expectLater(
          importer.restore(snapshot(), boxes,
              settingsBoxName: 'settings',
              tokenKey: token, beforeTokenPublish: () {
            settings.data[token] = 'new-login';
          }),
          throwsA(predicate((Object error) =>
              '$error'.toLowerCase().contains('concurrent'))));
      expect(settings.data[token], 'new-login');
      expect(events, isNot(contains('settings:put:token')));
      expect(events.where((event) => event == 'settings:clear'), hasLength(1));
    });
    test('rejects signed-in restore without writes', () async {
      settings.data[token] = 'existing';
      await expectLater(restore(snapshot()), throwsStateError);
      expect(events, isEmpty);
    });
    test('rejects unknown, missing or closed boxes before any write', () async {
      await expectLater(restore({'settings': {}}), throwsFormatException);
      await expectLater(
          restore({...snapshot(), 'extra': {}}), throwsFormatException);
      messages.open = false;
      await expectLater(restore(snapshot()), throwsStateError);
      expect(events, isEmpty);
    });
    test('validates the complete snapshot before any write', () async {
      final data = snapshot();
      data['messages']![true] = 'invalid Hive key';
      await expectLater(restore(data), throwsFormatException);
      expect(events, isEmpty);
    });
    test('validates Hive string key byte bounds before any write', () async {
      final data = snapshot();
      data['messages']!['é' * 128] = 'invalid Hive key';
      await expectLater(restore(data), throwsFormatException);
      expect(events, isEmpty);
    });
    for (final operation in ['clear', 'putAll', 'flush']) {
      test('rolls back every original entry after $operation fails', () async {
        settings.failOnce = operation;
        await expectLater(restore(snapshot()), throwsStateError);
        expect(messages.data, {9: 'old-message'});
        expect(settings.data,
            {'old': 'setting', 'oauth_pending_login': 'original'});
      });
    }
    test('reports rollback failure explicitly', () async {
      settings.failAlways = true;
      await expectLater(
          restore(snapshot()),
          throwsA(predicate((Object error) =>
              '$error'.toLowerCase().contains('rollback failed'))));
    });
    test('rolls back when publishing the token fails', () async {
      settings.failOnce = 'put:token';
      await expectLater(restore(snapshot()), throwsStateError);
      expect(messages.data, {9: 'old-message'});
      expect(
          settings.data, {'old': 'setting', 'oauth_pending_login': 'original'});
    });
    test('rolls back its own published token when the publication flush fails',
        () async {
      settings.before = (operation) async {
        if (operation == 'put:token') settings.failOnce = 'flush';
      };
      await expectLater(
          restore(snapshot()),
          throwsA(predicate((Object error) =>
              '$error'.contains('original database data was restored'))));
      expect(messages.data, {9: 'old-message'});
      expect(
          settings.data, {'old': 'setting', 'oauth_pending_login': 'original'});
    });
    test('rejects simultaneous restores on the same importer', () async {
      final entered = Completer<void>();
      final release = Completer<void>();
      messages.before = (operation) async {
        if (operation == 'clear') {
          entered.complete();
          await release.future;
        }
      };
      final first = restore(snapshot());
      await entered.future;
      await expectLater(restore(snapshot()), throwsStateError);
      release.complete();
      await first;
    });
    test('does not overwrite or roll back over a newly signed-in account',
        () async {
      settings.before = (operation) async {
        if (operation == 'flush') {
          settings.data[token] = 'new-login';
        }
      };
      await expectLater(
          restore(snapshot()),
          throwsA(predicate((Object error) =>
              '$error'.toLowerCase().contains('concurrent'))));
      expect(settings.data[token], 'new-login');
      expect(events.where((event) => event == 'messages:clear'), hasLength(1));
      expect(events, isNot(contains('settings:put:token')));
    });
    for (final name in ['messages', 'settings']) {
      for (final operation in ['clear', 'putAll', 'flush']) {
        test('preserves login arriving after $name $operation', () async {
          (name == 'messages' ? messages : settings).after = (completed) {
            if (completed == operation) settings.data[token] = 'new-login';
          };
          await expectLater(
              restore(snapshot()),
              throwsA(predicate((Object error) =>
                  '$error'.toLowerCase().contains('concurrent'))));
          expect(settings.data[token], 'new-login');
          expect(
              events.where((event) => event == 'messages:clear'), hasLength(1));
          expect(events, isNot(contains('settings:put:token')));
          if (name == 'messages') {
            expect(events, isNot(contains('settings:clear')));
          }
        });
      }
    }
    for (final name in ['messages', 'settings']) {
      for (final operation in ['clear', 'putAll', 'flush']) {
        test(
            'stops immediately for login arriving during rollback $name $operation',
            () async {
          var rollingBack = false;
          messages.failOnce = 'putAll';
          messages.before = (completed) async {
            if (completed == 'putAll') rollingBack = true;
          };
          (name == 'messages' ? messages : settings).after = (completed) {
            if (rollingBack && completed == operation) {
              settings.data[token] = 'new-login';
            }
          };
          await expectLater(
              restore(snapshot()),
              throwsA(predicate((Object error) =>
                  '$error'.toLowerCase().contains('concurrent'))));
          expect(settings.data[token], 'new-login');
          expect(events.last, '$name:$operation');
        });
      }
    }
    for (final operation in ['clear', 'putAll', 'flush']) {
      test('preserves login when rollback $operation also throws', () async {
        messages.failOnce = 'putAll';
        settings.failOnce = operation;
        settings.before = (completed) async {
          if (completed == operation) settings.data[token] = 'new-login';
        };
        await expectLater(
            restore(snapshot()),
            throwsA(predicate((Object error) =>
                '$error'.toLowerCase().contains('concurrent'))));
        expect(settings.data[token], 'new-login');
        expect(events.last, 'settings:$operation');
      });
    }
  });
}
