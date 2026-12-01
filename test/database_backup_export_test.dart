import 'dart:convert';
import 'dart:typed_data';

import 'package:archive/archive.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:webexlite/core/services/database_backup_export.dart';

Map<String, dynamic> databaseJson(Uint8List bytes) {
  final archive = ZipDecoder().decodeBytes(bytes, verify: true);
  expect(archive.files, hasLength(1));
  final file = archive.files.single;
  expect(file.name, 'database.json');
  expect(file.isFile, isTrue);
  expect(file.isSymbolicLink, isFalse);
  return jsonDecode(utf8.decode(file.content)) as Map<String, dynamic>;
}

void main() {
  Uint8List zipEnvelope(Map<String, dynamic> envelope,
      {String name = 'database.json'}) {
    final json = utf8.encode(jsonEncode(envelope));
    return Uint8List.fromList(ZipEncoder()
        .encode(Archive()..addFile(ArchiveFile(name, json.length, json))));
  }

  test('splits trusted backup into manifest and lossless per-database JSON',
      () {
    final exporter = DatabaseBackupExporter();
    final source = exporter.encode({
      'values': {
        0: [
          DateTime.utc(2026),
          Uint8List.fromList([0, 255]),
          double.nan,
          double.infinity
        ]
      },
      'empty_box': {},
    });
    final original = databaseJson(source);
    final split =
        (exporter as dynamic).encodeJsonFilesFromBackup(source) as Uint8List;
    final files = ZipDecoder().decodeBytes(split, verify: true).files;
    expect(files.map((f) => f.name).toList(),
        ['manifest.json', 'databases/values.json', 'databases/empty_box.json']);
    final manifest = jsonDecode(utf8.decode(files.first.content)) as Map;
    expect(manifest['createdAt'], original['createdAt']);
    expect(manifest['format'], original['format']);
    expect(manifest['version'], original['version']);
    expect(manifest['databases'], {
      'values': 'databases/values.json',
      'empty_box': 'databases/empty_box.json',
    });
    expect(utf8.decode(files.first.content), contains('\n  "format"'));
    final values = jsonDecode(utf8.decode(files[1].content)) as Map;
    expect(values['boxes'], {'values': original['boxes']['values']});
    final empty = jsonDecode(utf8.decode(files[2].content)) as Map;
    expect(empty['boxes'], {'empty_box': []});
  });

  test('split rejects invalid source envelope and unsafe database names', () {
    final valid = databaseJson(DatabaseBackupExporter().encode({'box': {}}));
    for (final bytes in [
      Uint8List.fromList([1, 2, 3]),
      zipEnvelope(valid, name: '../database.json'),
      zipEnvelope({...valid, 'format': 'unknown'}),
      zipEnvelope({
        ...valid,
        'boxes': {'../escape': []}
      }),
      zipEnvelope({
        ...valid,
        'boxes': {'box': [], 'BOX': []}
      }),
      zipEnvelope({
        ...valid,
        'boxes': {'box': 'not entries'}
      }),
    ]) {
      expect(
          () => (DatabaseBackupExporter() as dynamic)
              .encodeJsonFilesFromBackup(bytes),
          throwsFormatException);
    }
  });

  test('split applies aggregate JSON and archive output bounds', () {
    final exporter = DatabaseBackupExporter();
    final source = exporter.encode({for (var i = 0; i < 15; i++) 'box_$i': {}});
    final originalBytes = ZipDecoder().decodeBytes(source).single.size;
    expect(
        () => (DatabaseBackupExporter(maxJsonBytes: originalBytes) as dynamic)
            .encodeJsonFilesFromBackup(source),
        throwsFormatException);
    expect(
        () =>
            (DatabaseBackupExporter(maxArchiveBytes: source.length) as dynamic)
                .encodeJsonFilesFromBackup(source),
        throwsFormatException);
  });

  test('split preserves original multi-account manifest metadata unchanged',
      () {
    final source = DatabaseBackupExporter().encode({
      DatabaseBackupV2.metadataBox: {
        'manifest': DatabaseBackupV2.manifestFor([])
      },
      'settings': {
        'accountState': {
          'schemaVersion': 1,
          'activeUid': null,
          'selectionRevision': 0,
          'catalogRevision': 0,
        }
      },
      'accounts': {},
      for (final name in DatabaseBackupV2.legacyNames) 'quarantine_$name': {},
    });
    final original = databaseJson(source);
    final split = DatabaseBackupExporter().encodeJsonFilesFromBackup(source);
    final files = ZipDecoder().decodeBytes(split).files;
    final manifest = jsonDecode(utf8.decode(files.first.content)) as Map;
    expect(manifest['manifest'], original['manifest']);
    expect(manifest['version'], 2);
    expect(manifest['createdAt'], original['createdAt']);
    expect(files, hasLength((original['boxes'] as Map).length + 1));
    for (final file in files.skip(1)) {
      expect((jsonDecode(utf8.decode(file.content)) as Map)['manifest'],
          original['manifest']);
    }
    final totalJson = files.fold<int>(0, (sum, file) => sum + file.size);
    expect(
        () => DatabaseBackupExporter(maxJsonBytes: totalJson)
            .encodeJsonFilesFromBackup(source),
        returnsNormally);
    expect(
        () => DatabaseBackupExporter(maxJsonBytes: totalJson - 1)
            .encodeJsonFilesFromBackup(source),
        throwsFormatException);
  });

  test('exports exactly one portable versioned database JSON file', () {
    final before = DateTime.now().toUtc();
    final bytes = DatabaseBackupExporter().encode({
      'account': {'token': 'fixture-credential', 0: null},
      'empty_box': {},
    });
    expect(bytes.take(2), [0x50, 0x4b]);
    final data = databaseJson(bytes);
    expect(data.keys.toSet(), {'format', 'version', 'createdAt', 'boxes'});
    expect(data['format'], 'webexlite-database');
    expect(data['version'], 1);
    final createdAt = DateTime.parse(data['createdAt'] as String);
    expect(createdAt.isUtc, isTrue);
    expect(createdAt.isBefore(before), isFalse);
    expect(createdAt.isAfter(DateTime.now().toUtc()), isFalse);
    expect(data['boxes'], {
      'account': [
        [
          ['string', 'token'],
          ['string', 'fixture-credential'],
        ],
        [
          ['int', '0'],
          ['null'],
        ],
      ],
      'empty_box': [],
    });
  });

  test('tags all primitive values without losing numeric or date types', () {
    final utc = DateTime.utc(2026, 11, 29, 1, 2, 3, 4, 5);
    final local = DateTime(2026, 11, 29, 1, 2, 3, 4, 5);
    final data = databaseJson(DatabaseBackupExporter().encode({
      'values': {
        'all': [
          null,
          true,
          false,
          -9223372036854775808,
          1.0,
          -0.0,
          double.nan,
          double.infinity,
          double.negativeInfinity,
          'α\n"',
          Uint8List.fromList([0, 127, 255]),
          utc,
          local,
        ],
      },
    }));
    expect(data['boxes']['values'][0][1], [
      'list',
      [
        ['null'],
        ['bool', true],
        ['bool', false],
        ['int', '-9223372036854775808'],
        ['double', '1.0'],
        ['double', '-0.0'],
        ['double', 'NaN'],
        ['double', 'Infinity'],
        ['double', '-Infinity'],
        ['string', 'α\n"'],
        ['bytes', 'AH//'],
        ['date', utc.microsecondsSinceEpoch.toString(), true],
        ['date', local.microsecondsSinceEpoch.toString(), false],
      ],
    ]);
  });

  test('encodes the same UTC and local instant without timezone-dependent text',
      () {
    final utc = DateTime.utc(2026, 11, 29, 1, 2, 3, 4, 5);
    final local = utc.toLocal();
    expect(local.microsecondsSinceEpoch, utc.microsecondsSinceEpoch);
    final data = databaseJson(DatabaseBackupExporter().encode({
      'dates': {'utc': utc, 'local': local},
    }));
    final entries = data['boxes']['dates'] as List;
    expect(entries[0][1], ['date', '1795914123004005', true]);
    expect(entries[1][1], ['date', '1795914123004005', false]);
  });

  test('encodes nested map entries and Hive typed numeric lists losslessly',
      () {
    final data = databaseJson(DatabaseBackupExporter().encode({
      'values': {
        'nested': {
          null: [true],
          2: 'two',
          false: {'leaf': null},
        },
        'int32': Int32List.fromList([-2147483648, 2147483647]),
        'int64':
            Int64List.fromList([-9223372036854775808, 9223372036854775807]),
        'float32': Float32List.fromList([-0.0, double.nan, double.infinity]),
        'float64': Float64List.fromList([1.0, double.negativeInfinity]),
      },
    }));
    final entries = data['boxes']['values'] as List;
    expect(entries[0][1], [
      'map',
      [
        [
          ['null'],
          [
            'list',
            [
              ['bool', true]
            ]
          ],
        ],
        [
          ['int', '2'],
          ['string', 'two']
        ],
        [
          ['bool', false],
          [
            'map',
            [
              [
                ['string', 'leaf'],
                ['null']
              ]
            ]
          ],
        ],
      ],
    ]);
    expect(entries[1][1], [
      'int32list',
      [
        ['int', '-2147483648'],
        ['int', '2147483647']
      ]
    ]);
    expect(entries[2][1], [
      'int64list',
      [
        ['int', '-9223372036854775808'],
        ['int', '9223372036854775807']
      ]
    ]);
    expect(entries[3][1], [
      'float32list',
      [
        ['double', '-0.0'],
        ['double', 'NaN'],
        ['double', 'Infinity']
      ]
    ]);
    expect(entries[4][1], [
      'float64list',
      [
        ['double', '1.0'],
        ['double', '-Infinity']
      ]
    ]);
  });

  test('rejects unsafe box names and case-insensitive collisions', () {
    for (final name in [
      '',
      '../account',
      '/account',
      'a/b',
      'a\\b',
      'a.b',
      'a b',
      'a\n',
      'á'
    ]) {
      expect(() => DatabaseBackupExporter().encode({name: {}}),
          throwsFormatException);
    }
    expect(
        () => DatabaseBackupExporter().encode({'account': {}, 'ACCOUNT': {}}),
        throwsFormatException);
  });

  test('rejects invalid top-level Hive keys without leaking their content', () {
    for (final key in [
      null,
      -1,
      true,
      1.5,
      ['private-key']
    ]) {
      expect(
        () => DatabaseBackupExporter().encode({
          'account': {key: 'private-value'}
        }),
        throwsA(isA<FormatException>().having(
            (e) => e.toString(),
            'safe message',
            allOf(isNot(contains('private-key')),
                isNot(contains('private-value'))))),
      );
    }
  });

  test('accepts the maximum Hive integer key and rejects larger keys', () {
    expect(
        () => DatabaseBackupExporter().encode({
              'account': {0xffffffff: 'value'}
            }),
        returnsNormally);
    expect(
        () => DatabaseBackupExporter().encode({
              'account': {0x100000000: 'value'}
            }),
        throwsFormatException);
  });

  test('bounds Hive string keys by UTF-8 bytes rather than characters', () {
    final maximumKey = '${List.filled(127, 'α').join()}a';
    final oversizedKey = List.filled(128, 'α').join();
    expect(utf8.encode(maximumKey), hasLength(255));
    expect(utf8.encode(oversizedKey), hasLength(256));
    expect(
        () => DatabaseBackupExporter().encode({
              'account': {maximumKey: 'value'}
            }),
        returnsNormally);
    expect(
        () => DatabaseBackupExporter().encode({
              'account': {oversizedKey: 'value'}
            }),
        throwsA(isA<FormatException>().having((e) => e.toString(),
            'safe message', isNot(contains(oversizedKey)))));
  });

  test('rejects unsupported values instead of silently converting them', () {
    for (final value in [
      Object(),
      <int>{1, 2},
      Uint16List(1),
      ByteData(1)
    ]) {
      expect(
          () => DatabaseBackupExporter().encode({
                'account': {'value': value}
              }),
          throwsFormatException);
    }
  });

  test('bounds nested containers and cycles', () {
    final exporter = DatabaseBackupExporter(maxDepth: 2);
    expect(
        () => exporter.encode({
              'box': {
                'value': [
                  [0]
                ]
              }
            }),
        returnsNormally);
    expect(
        () => exporter.encode({
              'box': {
                'value': [
                  [
                    [0]
                  ]
                ]
              }
            }),
        throwsFormatException);
    final cycle = <dynamic>[];
    cycle.add(cycle);
    expect(
        () => DatabaseBackupExporter().encode({
              'box': {'value': cycle}
            }),
        throwsFormatException);
  });

  test('bounds JSON UTF-8 bytes before producing a ZIP', () {
    expect(
        () => DatabaseBackupExporter(maxJsonBytes: 200).encode({
              'box': {'value': List.filled(100, 'α').join()},
            }),
        throwsFormatException);
  });

  test('bounds compressed archive bytes', () {
    expect(
        () => DatabaseBackupExporter(maxArchiveBytes: 32).encode({'box': {}}),
        throwsFormatException);
  });
}
