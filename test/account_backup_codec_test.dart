import 'dart:convert';
import 'dart:typed_data';

import 'package:archive/archive.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:webexapis/core/apicontract.dart';
import 'package:webexlite/core/accounts/account_model.dart';
import 'package:webexlite/core/accounts/account_storage.dart';
import 'package:webexlite/core/services/database_backup_export.dart';
import 'package:webexlite/core/services/database_backup_import.dart';

const backupMetadata = '__webexlite_backup_v2__';
const uidA = '11111111-1111-4111-8111-111111111111';
const uidB = '22222222-2222-4222-8222-222222222222';
const legacyNames = {
  'settings',
  'currentuser',
  'block',
  'people',
  'search',
  'rooms',
  'messages',
  'meetings',
  'calls',
  'favorites',
  'webexlite'
};

Map<String, Map<dynamic, dynamic>> accountSnapshot() => {
      backupMetadata: {
        'manifest': {
          'accounts': {
            uidA: AccountStorage.namesFor(uidA),
            uidB: AccountStorage.namesFor(uidB)
          },
          'quarantine': legacyNames.toList(),
        }
      },
      'settings': {
        'AppTheme': 'Dark',
        'accountState': AccountState(
                activeUid: uidA, selectionRevision: 4, catalogRevision: 9)
            .toMap()
      },
      'accounts': {
        for (final uid in [uidA, uidB])
          uid: AccountRecord(
                  uid: uid,
                  userId: 'person-$uid',
                  token: Token(
                      accessToken: 'fixture-$uid',
                      refreshToken: 'fixture-refresh',
                      expiresIn: DateTime.utc(2035)),
                  credentialRevision: 3,
                  authState: AccountAuthState.signedIn)
              .toMap()
      },
      for (final uid in [uidA, uidB])
        for (final name in AccountStorage.logicalNames)
          AccountStorage.namespace(uid, name): <dynamic, dynamic>{},
      for (final name in legacyNames) 'quarantine_$name': <dynamic, dynamic>{},
    };

Map<String, dynamic> envelope(Uint8List zip) => Map<String, dynamic>.from(
    jsonDecode(utf8.decode(ZipDecoder().decodeBytes(zip).single.content))
        as Map);

Uint8List archiveEnvelope(Map<String, dynamic> data) {
  final content = utf8.encode(jsonEncode(data));
  return Uint8List.fromList(ZipEncoder().encode(Archive()
    ..addFile(ArchiveFile('database.json', content.length, content))));
}

void main() {
  const exporter = DatabaseBackupExporter();
  test('old eleven-store account backups gain empty canonical drafts stores',
      () {
    final data = envelope(exporter.encode(accountSnapshot()));
    final accounts = (data['manifest'] as Map)['accounts'] as Map;
    for (final uid in [uidA, uidB]) {
      final names = accounts[uid] as Map;
      final draftName = names.remove('drafts');
      if (draftName != null) (data['boxes'] as Map).remove(draftName);
    }
    final decoded = DatabaseBackupImporter().decode(archiveEnvelope(data));
    for (final uid in [uidA, uidB]) {
      expect(decoded[AccountStorage.namespace(uid, 'drafts')], isEmpty);
      expect(
          ((decoded[backupMetadata]!['manifest'] as Map)['accounts']
              as Map)[uid],
          AccountStorage.namesFor(uid));
    }
  });

  test('draft stores round trip while partial manifests remain rejected', () {
    final source = accountSnapshot();
    final name = AccountStorage.namespace(uidA, 'drafts');
    source[name]!['synthetic-room'] = {'version': 1, 'text': 'Unsent fixture'};
    expect(DatabaseBackupImporter().decode(exporter.encode(source)), source);
    final data = envelope(exporter.encode(source));
    final names = ((data['manifest'] as Map)['accounts'] as Map)[uidA] as Map;
    (data['boxes'] as Map).remove(names.remove('messages'));
    expect(() => DatabaseBackupImporter().decode(archiveEnvelope(data)),
        throwsFormatException);
  });

  test('v2 moves reserved metadata into strict versioned manifest envelope',
      () {
    final data = envelope(exporter.encode(accountSnapshot()));
    expect(data['version'], 2);
    expect(data.keys.toSet(),
        {'format', 'version', 'createdAt', 'boxes', 'manifest'});
    expect((data['boxes'] as Map).containsKey(backupMetadata), isFalse);
    expect((data['manifest'] as Map)['accounts'], hasLength(2));
  });

  test('v2 round trip retains inactive namespaces and typed legacy quarantine',
      () {
    final source = accountSnapshot();
    source[AccountStorage.namespace(uidB, 'messages')]!['inactive'] =
        'retained';
    source['quarantine_webexlite']!['unbound-draft'] =
        Uint8List.fromList([1, 2, 255]);
    final decoded = DatabaseBackupImporter().decode(exporter.encode(source));
    expect(decoded, source);
    expect(decoded['quarantine_webexlite']!['unbound-draft'], isA<Uint8List>());
  });

  test(
      'account epoch is optional in older backups but unknown keys stay invalid',
      () {
    final importer = DatabaseBackupImporter();
    final old = accountSnapshot();
    for (final row in old['accounts']!.values) {
      (row as Map).remove('notificationEpoch');
    }
    final decoded = importer.decode(exporter.encode(old));
    expect(
        AccountRecord.fromMap(decoded['accounts']![uidA] as Map)
            .notificationEpoch,
        0);
    final current = accountSnapshot();
    (current['accounts']![uidA] as Map)['notificationEpoch'] = 5;
    expect(
        AccountRecord.fromMap(importer
                .decode(exporter.encode(current))['accounts']![uidA] as Map)
            .notificationEpoch,
        5);
    (current['accounts']![uidA] as Map)['unknownAccountField'] = true;
    expect(() => exporter.encode(current), throwsFormatException);
  });

  test('v2 retains retired device preference keys for archive compatibility',
      () {
    final source = accountSnapshot();
    source['settings']!.addAll({'Subtitle': true, 'MessageOverlay': false});

    final zip = exporter.encode(source);
    final decoded = DatabaseBackupImporter().decode(zip);

    expect(envelope(zip)['version'], 2);
    expect(decoded['settings'], source['settings']);
    expect(decoded['settings']!['Subtitle'], isTrue);
    expect(decoded['settings']!['MessageOverlay'], isFalse);
  });

  Map<String, dynamic> oldUpdatePreferenceEnvelope() {
    final data = envelope(exporter.encode(accountSnapshot()));
    final quarantine = (data['boxes'] as Map)['quarantine_settings'] as List;
    for (final key in [
      'app_update_automatic_checks',
      'app_update_automatic_downloads'
    ]) {
      quarantine.add([
        ['string', key],
        ['bool', false]
      ]);
    }
    quarantine.add([
      ['string', 'retained-note'],
      ['string', 'Synthetic retained note']
    ]);
    return data;
  }

  test(
      'old v2 quarantined update flags become active preferences without data loss',
      () {
    final data = oldUpdatePreferenceEnvelope();
    final decoded = DatabaseBackupImporter().decode(archiveEnvelope(data));
    expect(decoded['settings']!['app_update_automatic_checks'], isFalse);
    expect(decoded['settings']!['app_update_automatic_downloads'], isFalse);
    expect(decoded['quarantine_settings'],
        {'retained-note': 'Synthetic retained note'});
    expect(DatabaseBackupImporter().decode(exporter.encode(decoded)), decoded);
  });

  test('old v2 update-flag compatibility rejects nonboolean values', () {
    final data = oldUpdatePreferenceEnvelope();
    final quarantine = (data['boxes'] as Map)['quarantine_settings'] as List;
    (quarantine.first as List)[1] = ['string', 'false'];
    expect(() => DatabaseBackupImporter().decode(archiveEnvelope(data)),
        throwsFormatException);
  });

  for (final value in [false, true]) {
    test(
        'old v2 update-flag compatibility rejects duplicate active value $value',
        () {
      final data = oldUpdatePreferenceEnvelope();
      ((data['boxes'] as Map)['settings'] as List).add([
        ['string', 'app_update_automatic_checks'],
        ['bool', value]
      ]);
      expect(() => DatabaseBackupImporter().decode(archiveEnvelope(data)),
          throwsFormatException);
    });
  }

  test(
      'old v2 update-flag compatibility does not relax other quarantine restrictions',
      () {
    final data = oldUpdatePreferenceEnvelope();
    ((data['boxes'] as Map)['quarantine_settings'] as List).add([
      ['string', 'AppTheme'],
      ['string', 'Dark']
    ]);
    expect(() => DatabaseBackupImporter().decode(archiveEnvelope(data)),
        throwsFormatException);
    final source = accountSnapshot();
    source['quarantine_settings']!['app_update_automatic_checks'] = false;
    expect(() => exporter.encode(source), throwsFormatException);
  });

  final invalid = <String, void Function(Map<String, Map<dynamic, dynamic>>)>{
    'foreign namespace': (data) =>
        data[AccountStorage.namespace(uidB, 'messages')] = {'value': true}
          ..addAll(data.remove(AccountStorage.namespace(uidA, 'messages'))!),
    'unknown namespace': (data) =>
        data['acct_11111111111141118111111111111111_foreign'] = {},
    'path traversal manifest': (data) =>
        ((data[backupMetadata]!['manifest'] as Map)['accounts'] as Map)[uidA]
            ['rooms'] = '../rooms',
    'duplicate derived namespace': (data) =>
        ((data[backupMetadata]!['manifest'] as Map)['accounts'] as Map)[uidA]
            ['rooms'] = AccountStorage.namespace(uidA, 'messages'),
    'foreign manifest UID': (data) =>
        ((data[backupMetadata]!['manifest'] as Map)['accounts']
                as Map)['33333333-3333-4333-8333-333333333333'] =
            AccountStorage.namesFor('33333333-3333-4333-8333-333333333333'),
    'unknown manifest key': (data) =>
        (data[backupMetadata]!['manifest'] as Map)['extra'] = true,
    'unknown device preference': (data) =>
        data['settings']!['UnknownPreference'] = true,
    'duplicate quarantine': (data) =>
        ((data[backupMetadata]!['manifest'] as Map)['quarantine'] as List)
            .add('messages'),
    'unknown quarantine': (data) =>
        ((data[backupMetadata]!['manifest'] as Map)['quarantine'] as List)
            .add('../messages'),
    'catalog journal': (data) => data['accounts']!['__account_journal__'] = {},
    'extra account field': (data) =>
        (data['accounts']![uidA] as Map)['extra'] = true,
    'invalid active selection': (data) => (data['settings']!['accountState']
        as Map)['activeUid'] = '33333333-3333-4333-8333-333333333333',
    'extra token field': (data) => ((data['accounts']![uidA] as Map)['token']
        as Map)['vaultKey'] = 'not-exportable',
    'retired quarantine credential': (data) =>
        data['quarantine_settings']!['Token'] = {'accessToken': 'retired'},
  };
  for (final entry in invalid.entries) {
    test('v2 rejects ${entry.key} before archive creation', () {
      final snapshot = accountSnapshot();
      entry.value(snapshot);
      expect(() => exporter.encode(snapshot), throwsFormatException);
    });
  }

  test('v2 decoder rejects extra envelope fields and missing manifest', () {
    final valid = envelope(exporter.encode(accountSnapshot()));
    expect(
        () => DatabaseBackupImporter()
            .decode(archiveEnvelope({...valid, 'version': 2, 'extra': true})),
        throwsFormatException);
    valid.remove('manifest');
    expect(
        () => DatabaseBackupImporter()
            .decode(archiveEnvelope({...valid, 'version': 2})),
        throwsFormatException);
  });

  test('v1 exact legacy payload including sole Token remains version 1', () {
    final source = {for (final name in legacyNames) name: <dynamic, dynamic>{}};
    source['settings']!['Token'] = {'accessToken': 'legacy-fixture'};
    final zip = exporter.encode(source);
    expect(envelope(zip)['version'], 1);
    expect(DatabaseBackupImporter().decode(zip), source);
  });
}
