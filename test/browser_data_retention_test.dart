@TestOn('browser')
library;

import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:hive_ce/hive.dart';
import 'package:webexlite/core/accounts/account_storage.dart';
import 'package:webexlite/core/services/database_backup_export.dart';
import 'package:webexlite/core/services/database_backup_import.dart';

import 'account_backup_codec_test.dart' as fixture;

void main() {
  final created = <String>[];
  final boxes = <String, Box<dynamic>>{};

  tearDown(() async {
    await Hive.close();
    for (final name in created) {
      await Hive.deleteBoxFromDisk(name);
    }
    boxes.clear();
    created.clear();
  });

  test(
      'IndexedDB retains both accounts and every store after ZIP restore/reopen',
      () async {
    final source = fixture.accountSnapshot();
    source['settings']!.addAll({
      'app_update_automatic_checks': false,
      'app_update_automatic_downloads': false,
    });
    for (final uid in [fixture.uidA, fixture.uidB]) {
      for (final logical in AccountStorage.logicalNames) {
        final name = AccountStorage.namespace(uid, logical);
        source[name]!['retained'] = {
          'owner': uid,
          'store': logical,
          'bytes': Uint8List.fromList([0, 128, 255]),
          'values': [true, null, 3.5],
        };
      }
      source[AccountStorage.namespace(uid, 'favorites')]!['room-$uid'] = {
        'id': 'room-$uid',
        'title': 'Synthetic favorite',
        'type': 'group',
      };
      source[AccountStorage.namespace(uid, 'preferences')]![
          'chat_sections_v1'] = {
        'tech': {
          'name': 'Tech',
          'incarnation': 'synthetic-section',
          'rooms': {
            'room-$uid': {'id': 'room-$uid', 'title': 'Synthetic favorite'}
          },
        },
      };
      source[AccountStorage.namespace(uid, 'drafts')]!['["room",null]'] = {
        'version': 1,
        'revision': 'synthetic-revision',
        'snapshot': {'text': 'Unsent synthetic draft'},
      };
    }
    final payload = Map<String, Map<dynamic, dynamic>>.of(source)
      ..remove(DatabaseBackupV2.metadataBox);
    for (final name in payload.keys) {
      // The Flutter Chrome runner owns an isolated temporary browser profile.
      // Refuse to overwrite even unexpected data inside that test profile.
      expect(await Hive.boxExists(name), isFalse);
      final box = await Hive.openBox<dynamic>(name);
      created.add(name);
      boxes[name] = box;
      await box.putAll(payload[name]!);
      await box.flush();
    }
    await Hive.close();
    for (final name in payload.keys) {
      boxes[name] = await Hive.openBox<dynamic>(name);
      expect(boxes[name]!.toMap(), payload[name],
          reason: 'Initial reopen: $name');
    }

    final zip = const DatabaseBackupExporter().encode({
      DatabaseBackupV2.metadataBox: source[DatabaseBackupV2.metadataBox]!,
      for (final entry in boxes.entries) entry.key: entry.value.toMap(),
    });
    final importer = DatabaseBackupImporter();
    final restored = importer.decode(zip)..remove(DatabaseBackupV2.metadataBox);
    for (final box in boxes.values) {
      await box.clear();
      await box.put('destination-only', 'Must disappear on restore');
      await box.flush();
    }
    await importer.restoreAll(restored, boxes,
        settingsBoxName: 'settings', catalogBoxName: 'accounts');
    await Hive.close();
    for (final name in payload.keys) {
      boxes[name] = await Hive.openBox<dynamic>(name);
      expect(boxes[name]!.toMap(), payload[name],
          reason: 'Restored reopen: $name');
    }
  });
}
