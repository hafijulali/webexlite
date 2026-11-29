import 'dart:typed_data';

import 'package:hive_ce/hive.dart';

import '../../init.dart' as app;
import '../constants/constants.dart';
import 'database_backup_export.dart';
import 'database_backup_import.dart';

typedef DatabaseSnapshot = Map<String, Map<dynamic, dynamic>>;

abstract interface class DatabaseBackupOperations {
  bool get canImport;
  Future<Uint8List> exportBackup();
  DatabaseSnapshot inspectBackup(Uint8List bytes);
  Future<void> restoreBackup(DatabaseSnapshot snapshot);
}

/// Takes logical snapshots of the open boxes, never the documents directory or
/// live Hive files. Session credentials are deliberately part of the backup.
class AppDatabaseBackup implements DatabaseBackupOperations {
  static bool _working = false;
  final _exporter = const DatabaseBackupExporter();
  final _importer = DatabaseBackupImporter();

  @override
  bool get canImport =>
      app.token == null &&
      app.accessToken == null &&
      app.settingsDatabase?.get(Constants().tokenSettingsKey) == null;

  Map<String, Box<dynamic>> _boxes() {
    final result = <String, Box<dynamic>>{};
    final boxes = [
      app.settingsDatabase,
      app.currentUserDatabase,
      app.blockDatabase,
      app.peopleDatabase,
      app.searchDatabase,
      app.roomsDatabase,
      app.messagesDatabase,
      app.meetingsDatabase,
      app.callsDatabase,
      app.favoritesDatabase,
    ];
    final legacy = Constants().appName;
    if (!Hive.isBoxOpen(legacy)) {
      throw StateError('Database is not ready. Restart the app and try again.');
    }
    boxes.add(Hive.box<dynamic>(legacy));
    for (final box in boxes) {
      if (box == null || !box.isOpen || result.containsKey(box.name)) {
        throw StateError(
            'Database is not ready. Restart the app and try again.');
      }
      result[box.name] = box;
    }
    return result;
  }

  Future<T> _exclusive<T>(Future<T> Function() operation) async {
    if (_working) {
      throw StateError('Another database operation is in progress.');
    }
    _working = true;
    try {
      return await operation();
    } finally {
      _working = false;
    }
  }

  @override
  Future<Uint8List> exportBackup() => _exclusive(() async {
        final boxes = _boxes();
        for (final box in boxes.values) {
          await box.flush();
        }
        // No await between reading boxes and encoding: asynchronous writers
        // cannot interleave with this in-memory snapshot on the UI isolate.
        return _exporter.encode({
          for (final entry in boxes.entries) entry.key: entry.value.toMap(),
        });
      });

  @override
  DatabaseSnapshot inspectBackup(Uint8List bytes) {
    final snapshot = _importer.decode(bytes);
    final names = _boxes().keys.toSet();
    if (snapshot.length != names.length || !names.containsAll(snapshot.keys)) {
      throw const FormatException(
          'This ZIP does not contain all app databases.');
    }
    return snapshot;
  }

  void _refreshSettings() {
    final settings = app.settingsDatabase!;
    final constants = Constants();
    T read<T>(String key, T fallback) {
      final value = settings.get(key);
      return value is T ? value : fallback;
    }

    app.showSubtitle = read(constants.showSubtitleKey, false);
    app.currentPageIndex = read(constants.landingPageSettingsKey, 0);
    app.useMaterial3 = read(constants.material3SettingsKey, true);
    final size = read<num>(constants.fontSizeSettingsKey, 10.0).toDouble();
    app.fontSize = size.isFinite && size > 0 ? size : 10.0;
    final limit = read(constants.maxItemsSettingsKey, 20);
    app.maxItems = limit > 0 ? limit : 20;
    app.appThemeNotifier.value =
        read(constants.appThemeSettingsKey, constants.systemTheme);
  }

  @override
  Future<void> restoreBackup(DatabaseSnapshot snapshot) => _exclusive(() async {
        if (!canImport) throw StateError('Sign out before importing a backup.');
        final boxes = _boxes();
        ++app.currentAccountGeneration;
        app.currentUserEmail = null;
        try {
          await _importer.restore(snapshot, boxes,
              settingsBoxName: app.settingsDatabase!.name,
              tokenKey: Constants().tokenSettingsKey,
              // The token watcher may activate the account immediately. Apply
              // restored runtime preferences before that publication happens.
              beforeTokenPublish: _refreshSettings);
        } catch (_) {
          // A failed publication may roll storage back after refreshing caches.
          // Reflect whichever settings remain after recovery, not the snapshot.
          _refreshSettings();
          rethrow;
        }
      });
}
