import 'dart:io';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:hive_ce/hive.dart';
import 'package:webexlite/core/services/database_capacity.dart';
import 'package:webexlite/core/services/hive_capacity_native.dart';
import 'package:webexlite/core/services/protected_database_box.dart';
import 'package:webexlite/core/services/room_participants.dart';
import 'package:webexlite/core/services/settings_journal_recovery.dart';
import 'package:webexlite/core/services/startup_failure.dart';

void main() {
  late Directory directory;

  setUp(() async {
    directory = await Directory.systemTemp.createTemp('webex-database-cap-');
    Hive.init(directory.path);
  });
  tearDown(() async {
    onDatabaseCapacityDiagnostic = null;
    await Hive.close();
    await directory.delete(recursive: true);
  });

  Future<Box<dynamic>> open(String name) => Hive.openBox<dynamic>(name,
      crashRecovery: false, compactionStrategy: (_, __) => false);

  test('real decimal-cap writes compact stale frames with headroom', () async {
    const tenMb = 10000000;
    final raw = await open('favorites');
    final db = guardEagerBox(raw);
    final data = Uint8List(tenMb);
    final file = File(raw.path!);
    await db.put('Token', 'synthetic');
    var priorBytes = 0;
    var reclaimed = false;
    for (var i = 0; i < 12; i++) {
      data[0] = i;
      await db.put('protected-snapshot', data);
      final bytes = await file.length();
      expect(bytes, lessThan(activeDatabaseByteLimit));
      reclaimed |= bytes < priorBytes;
      priorBytes = bytes;
    }
    expect(reclaimed, isTrue);
    await db.close();
    final reopened = await open('favorites');
    expect(reopened.get('Token'), 'synthetic');
    expect((reopened.get('protected-snapshot') as Uint8List).first, 11);
  });

  test('legacy settings above 100 MB trim without losing live values',
      () async {
    final original = await open('settings');
    final value = Uint8List(27000000);
    for (var i = 0; i < 4; i++) {
      await original.put('stale', value);
    }
    await original.delete('stale');
    await original.put('settings', 'keep');
    await original.put('Token', 'credential');
    await original.put('local-unread-v2:synthetic', {'count': 7});
    await original.close();
    final source = File('${directory.path}/settings.hive');
    final initial = await source.length();
    expect(initial, greaterThan(activeDatabaseByteLimit));
    final inspection = await inspectSettingsRepair(directory.path);
    expect(inspection.action, SettingsRepairAction.trim);
    await applySettingsRepair(directory.path, inspection);
    expect(await File('${source.path}.pre-recovery').length(), initial);
    expect(await source.length(), lessThan(activeDatabaseByteLimit));
    expect((await open('settings')).toMap(), {
      'settings': 'keep',
      'Token': 'credential',
      'local-unread-v2:synthetic': {'count': 7},
    });
  });

  test('normal settings cannot create a value its startup reader rejects',
      () async {
    final raw = await open('settings');
    final db = guardEagerBox(raw);
    await db.put('Token', 'keep');
    await expectLater(
        db.put('protected-large-value', Uint8List(41 * 1024 * 1024)),
        throwsA(isA<DatabaseCapacityFailure>().having((error) => error.limit,
            'settings record limit', 40 * 1024 * 1024)));
    await db.close();
    await recoverSettingsJournal(directory.path);
    expect((await open('settings')).toMap(), {'Token': 'keep'});
  });

  test('protected overflow is unchanged and diagnoses archive separately',
      () async {
    final raw = await open('drafts');
    await raw.put('draft', Uint8List(8700));
    final file = File(raw.path!);
    final copy = File('${file.path}.pre-recovery');
    await copy.writeAsBytes([1, 2, 3]);
    final original = await file.readAsBytes();
    final diagnostics = <String>[];
    onDatabaseCapacityDiagnostic = diagnostics.add;
    final db = ProtectedDatabaseBox(raw, byteLimit: 10000);
    await expectLater(
        db.put('queued', Uint8List(1000)),
        throwsA(isA<DatabaseCapacityFailure>().having((error) => error.reason,
            'reason', DatabaseCapacityReason.protectedDataWouldExceedLimit)));
    expect(await file.readAsBytes(), original);
    expect(diagnostics.single, contains('store=drafts'));
    expect(diagnostics.single, contains('preservedArchiveBytes=3'));
    expect(diagnostics.single, isNot(contains('draft\u003d')));
    await db.close();
    expect(((await open('drafts')).get('draft') as Uint8List).length, 8700);
  });

  test('concurrent writes cannot reserve the same free journal bytes',
      () async {
    final raw = await open('favorites');
    final db = ProtectedDatabaseBox(raw, byteLimit: 10000);
    final payload = Uint8List(6500);
    final results = await Future.wait([
      for (final key in ['first', 'second'])
        db
            .put(key, payload)
            .then<Object?>((_) => null, onError: (Object error) => error),
    ]);
    expect(results.whereType<DatabaseCapacityFailure>().length, 1);
    expect(db.keys.toList(), ['first']);
    expect(await File(raw.path!).length(), lessThan(10000));
  });

  test('only oldest downloaded roster rows are evicted at pressure', () async {
    final raw = await open('preferences');
    await raw.put('local-unread-v2:synthetic', Uint8List(3500));
    final db = ProtectedDatabaseBox(raw, byteLimit: 5000);
    Map<String, dynamic> roster(int age) => {
          'fetchedAt': age,
          'people': [
            {'personId': 'synthetic', 'name': 'p' * 260, 'email': ''}
          ],
        };
    // Intentionally supply the newest first, so insertion order cannot win.
    await RoomParticipants.persistRosterCache(
        db,
        {
          'newest': roster(30),
          'oldest': roster(10),
          'middle': roster(20),
        },
        () => true);
    final rows = db.get('roomParticipants.v1') as Map;
    expect(rows.keys, ['newest']);
    expect((db.get('local-unread-v2:synthetic') as Uint8List).length, 3500);
  });

  test('interrupted compaction preserves both files and blocks growth',
      () async {
    final raw = await open('favorites');
    await raw.put('keep', Uint8List(8500));
    final file = File(raw.path!);
    final prior = await file.readAsBytes();
    final companion = File('${file.path}c');
    await companion.writeAsBytes([11, 12, 13]);
    final db = ProtectedDatabaseBox(raw, byteLimit: 10000);
    await expectLater(
        db.put('more', Uint8List(700)),
        throwsA(isA<DatabaseCapacityFailure>().having(
            (error) => error.temporary, 'separate compaction temp bytes', 3)));
    expect(await file.readAsBytes(), prior);
    expect(await companion.readAsBytes(), [11, 12, 13]);
    await db.close();
    await expectLater(guardHiveOpen(directory.path, 'favorites'),
        throwsA(isA<DatabaseCapacityFailure>()));
    expect(await companion.readAsBytes(), [11, 12, 13]);
  });

  test('capacity diagnostics round-trip without account IDs or values', () {
    final failure = StartupFailure.capture(
        StartupPhase.databaseRuntime,
        DatabaseCapacityFailure('acct_${'a' * 32}_preferences',
            DatabaseCapacityReason.protectedDataWouldExceedLimit,
            active: 99000000,
            projected: 100000123,
            live: 99000000,
            temporary: 456,
            archive: 789));
    final received = StartupFailure.fromRecoveryParameters(
        failure.recoveryParameters.split('/'));
    expect(received.capacityIssue?.store, 'preferences');
    expect(received.displayDiagnostic, contains('compactionTempBytes=456'));
    expect(received.displayDiagnostic, contains('preservedArchiveBytes=789'));
    expect(received.displayDiagnostic, isNot(contains('a' * 32)));
  });
}
