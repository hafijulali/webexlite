@TestOn('vm')
library;

import 'dart:io';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:hive_ce/hive.dart';
import 'package:webexlite/core/services/legacy_database_policy.dart';
import 'package:webexlite/core/constants/constants.dart';
import 'package:webexlite/core/services/database_backup_app.dart';
import 'package:webexlite/core/services/database_backup_export.dart';
import 'package:webexlite/core/services/database_backup_import.dart';
import 'package:webexlite/init.dart' as app;

void main() {
  setUp(() => useLegacyDatabases = true);
  tearDown(() => useLegacyDatabases = false);
  late Directory directory;
  late Map<String, Box<dynamic>> boxes;
  final constants = Constants();
  setUp(() async {
    directory = await Directory.systemTemp.createTemp('webexlite-backup-test-');
    Hive.init(directory.path);
    boxes = {};
    for (final name in [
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
      constants.appName,
    ]) {
      final box = await Hive.openBox<dynamic>(name);
      boxes[box.name] = box;
    }
    app.settingsDatabase = boxes['settings'];
    app.currentUserDatabase = boxes['currentuser'];
    app.blockDatabase = boxes['block'];
    app.peopleDatabase = boxes['people'];
    app.searchDatabase = boxes['search'];
    app.roomsDatabase = boxes['rooms'];
    app.messagesDatabase = boxes['messages'];
    app.meetingsDatabase = boxes['meetings'];
    app.callsDatabase = boxes['calls'];
    app.favoritesDatabase = boxes['favorites'];
    app.token = null;
    app.accessToken = null;
  });
  tearDown(() async {
    await Hive.close();
    await directory.delete(recursive: true);
    app.settingsDatabase = null;
    app.currentUserDatabase = null;
    app.blockDatabase = null;
    app.peopleDatabase = null;
    app.searchDatabase = null;
    app.roomsDatabase = null;
    app.messagesDatabase = null;
    app.meetingsDatabase = null;
    app.callsDatabase = null;
    app.favoritesDatabase = null;
    app.token = null;
    app.accessToken = null;
  });

  test('all eleven real Hive boxes round trip through independent ZIP services',
      () async {
    for (final entry in boxes.entries) {
      await entry.value.put('marker', entry.key);
    }
    final credential = {
      'accessToken': 'test-only-token',
      'refreshToken': 'test-only-refresh'
    };
    await boxes['settings']!.put(constants.tokenSettingsKey, credential);
    await boxes['settings']!.put('oauth_pending_login', {'state': 'obsolete'});
    await boxes['settings']!.put('code_verifier', 'obsolete');
    await boxes['settings']!.putAll({
      constants.maxItemsSettingsKey: 50,
      constants.landingPageSettingsKey: 1,
      'Subtitle': true, // Historical preference remains inert archive data.
      constants.fontSizeSettingsKey: 18.0,
      constants.material3SettingsKey: false,
    });
    await boxes['messages']!.put(7, {
      'text': 'hello',
      'bytes': Uint8List.fromList([0, 1, 255]),
      'nested': [
        true,
        null,
        {3: 2.5}
      ],
    });
    final backup = AppDatabaseBackup();
    final bytes = await backup.exportBackup();
    expect(bytes.take(2), [0x50, 0x4b]);
    final snapshot = backup.inspectBackup(bytes);
    expect(snapshot.length, 11);
    for (final box in boxes.values) {
      await box.clear();
    }
    await boxes['messages']!.put('destination-only', 'remove me');
    // Destination preferences have already been cached before importing.
    app.maxItems = 20;
    app.currentPageIndex = 0;
    app.fontSize = 10.0;
    app.useMaterial3 = true;
    expect(backup.canImport, isTrue);
    final tokenEvents = <bool>[];
    final subscription = boxes['settings']!
        .watch(key: constants.tokenSettingsKey)
        .listen((event) {
      if (!event.deleted) {
        tokenEvents.add(boxes['messages']!.containsKey(7) &&
            !boxes['messages']!.containsKey('destination-only') &&
            app.maxItems == 50 &&
            app.currentPageIndex == 1 &&
            app.fontSize == 18.0 &&
            !app.useMaterial3);
      }
    });
    await backup.restoreBackup(snapshot);
    await Future<void>.delayed(Duration.zero);
    await subscription.cancel();
    for (final entry in boxes.entries) {
      expect(entry.value.get('marker'), entry.key);
    }
    expect(boxes['settings']!.get(constants.tokenSettingsKey), credential);
    expect(boxes['settings']!.containsKey('oauth_pending_login'), isFalse);
    expect(boxes['settings']!.containsKey('code_verifier'), isFalse);
    expect(boxes['messages']!.get(7), snapshot['messages']![7]);
    expect(boxes['messages']!.containsKey('destination-only'), isFalse);
    expect(app.maxItems, 50);
    expect(app.currentPageIndex, 1);
    expect(boxes['settings']!.get('Subtitle'), isTrue);
    expect(app.fontSize, 18.0);
    expect(app.useMaterial3, isFalse);
    expect(tokenEvents, [true]);
  });

  test('missing open box cannot silently produce an incomplete backup',
      () async {
    app.currentUserDatabase = null;
    await expectLater(AppDatabaseBackup().exportBackup(), throwsStateError);
  });

  test('independent codecs preserve date instants and UTC/local flags', () {
    final utc =
        DateTime.fromMicrosecondsSinceEpoch(1795932345123456, isUtc: true);
    final local = utc.toLocal();
    final bytes = const DatabaseBackupExporter().encode({
      'settings': {'utc': utc, 'local': local},
    });
    final restored = DatabaseBackupImporter().decode(bytes)['settings']!;
    for (final key in ['utc', 'local']) {
      final date = restored[key] as DateTime;
      expect(date.microsecondsSinceEpoch, utc.microsecondsSinceEpoch);
      expect(date.isUtc, key == 'utc');
    }
  });

  test('signed-in Settings restore replaces the full database', () async {
    final backup = AppDatabaseBackup();
    final snapshot = backup.inspectBackup(await backup.exportBackup());
    await boxes['settings']!
        .put(constants.tokenSettingsKey, {'accessToken': 'existing'});
    await boxes['messages']!.put('keep', 'existing-data');
    expect(backup.canImport, isTrue);
    await backup.restoreBackup(snapshot);
    expect(boxes['messages']!.containsKey('keep'), isFalse);
    expect(boxes['settings']!.get(constants.tokenSettingsKey), isNull);
  });

  test('import readiness requires all known database boxes', () async {
    app.currentUserDatabase = null;
    expect(AppDatabaseBackup().canImport, isFalse);
  });

  test('invalid direct snapshot never signs out or changes the current account',
      () async {
    final credential = {'accessToken': 'existing'};
    await boxes['settings']!.put(constants.tokenSettingsKey, credential);
    await boxes['messages']!.put('keep', 'existing-data');
    await expectLater(AppDatabaseBackup().restoreBackup({'settings': {}}),
        throwsFormatException);
    expect(boxes['settings']!.get(constants.tokenSettingsKey), credential);
    expect(boxes['messages']!.get('keep'), 'existing-data');
  });
}
