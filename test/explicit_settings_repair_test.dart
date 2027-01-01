import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:archive/archive.dart' show getCrc32;
import 'package:webexlite/core/theme/material_compat.dart'
    show ExpansionTile, Size;
import 'package:flutter_test/flutter_test.dart';
import 'package:hive_ce/hive_ce.dart';
import 'package:webexlite/core/services/settings_issue.dart';
import 'package:webexlite/core/services/settings_journal_recovery.dart';
import 'package:webexlite/core/services/startup_failure.dart';
import 'package:webexlite/main.dart';
import 'package:webexlite/init.dart' as app_storage;

Uint8List frame(String name, List<int> value) {
  final key = utf8.encode(name);
  final size = 10 + key.length + value.length;
  final bytes = Uint8List(size);
  final fields = ByteData.sublistView(bytes);
  fields.setUint32(0, size, Endian.little);
  bytes[4] = 1;
  bytes[5] = key.length;
  bytes.setRange(6, 6 + key.length, key);
  bytes.setRange(6 + key.length, size - 4, value);
  fields.setUint32(size - 4,
      getCrc32(Uint8List.sublistView(bytes, 0, size - 4)), Endian.little);
  return bytes;
}

Matcher failsFor(SettingsReason reason) =>
    throwsA(isA<SettingsIssue>().having((e) => e.reason, 'reason', reason));

void main() {
  late Directory directory;
  late File settings;

  setUp(() async {
    directory = await Directory.systemTemp.createTemp('webex-repair-test-');
    settings = File('${directory.path}/settings.hive');
    Hive.init(directory.path);
  });

  tearDown(() async {
    await Hive.close();
    await directory.delete(recursive: true);
  });

  test('verified oversized journal needs consent and trims only stale frames',
      () async {
    final box = await Hive.openBox<dynamic>('settings',
        compactionStrategy: (_, __) => false);
    final value = Uint8List(34 * 1024 * 1024);
    await box.put('stale', value);
    await box.put('stale', value);
    await box.delete('stale');
    await box.put('Token', 'synthetic');
    await box.put('accountState', {'sentinel': true});
    await box.put('local-unread-v2:synthetic', {'sentinel': 5});
    await box.close();
    final originalSize = await settings.length();
    await expectLater(
        recoverSettingsJournal(directory.path, requireExplicitRepair: true),
        failsFor(SettingsReason.trimRequired));
    final plan = await inspectSettingsRepair(directory.path);
    expect(plan.action, SettingsRepairAction.trim);
    expect(await settings.length(), originalSize);
    await applySettingsRepair(directory.path, plan);
    final archive = File('${settings.path}.pre-recovery');
    expect(await archive.length(), originalSize);
    final reopened =
        await Hive.openBox<dynamic>('settings', crashRecovery: false);
    expect(reopened.toMap(), {
      'Token': 'synthetic',
      'accountState': {'sentinel': true},
      'local-unread-v2:synthetic': {'sentinel': 5},
    });
  });

  test('space-saving repair keeps all live frames in both primary and rollback',
      () async {
    final box = await Hive.openBox<dynamic>('settings',
        compactionStrategy: (_, __) => false);
    final large = Platform.environment['WEBEXLITE_VERIFY_LARGE_JOURNAL'] == '1';
    final old = Uint8List((large ? 34 : 1) * 1024 * 1024);
    for (var i = 0; i < (large ? 64 : 2); i++) {
      await box.put('stale', old);
    }
    await box.delete('stale');
    await box.putAll({'Token': 'synthetic', 'draft': 'local'});
    await box.close();
    final before = await settings.length();
    if (large) expect(before, greaterThan(2000000000));
    final plan = await inspectSettingsRepair(directory.path);
    await applySettingsRepair(directory.path, plan, compactRollback: true);
    final rollback = File('${settings.path}.pre-recovery');
    expect(await rollback.readAsBytes(), await settings.readAsBytes());
    expect(await rollback.length() + await settings.length(), lessThan(before));
    final reopened =
        await Hive.openBox<dynamic>('settings', crashRecovery: false);
    expect(reopened.toMap(), {'Token': 'synthetic', 'draft': 'local'});
  });

  test(
      'retained settings journal removes stale frames without changing its snapshot',
      () async {
    final old = Uint8List(1024 * 1024);
    Future<Box<dynamic>> open() async =>
        Hive.openBox<dynamic>('settings', compactionStrategy: (_, __) => false);
    final archived = await open();
    await archived.put('archiveOnly', old);
    await archived.put('archiveOnly', 'backup value');
    await archived.close();
    final backupSize = await settings.length();
    final backup = await settings.rename('${settings.path}.pre-recovery');
    final primary = await open();
    await primary.put('accountState', {'current': true});
    await primary.close();
    final activeBytes = await settings.readAsBytes();

    final repair =
        await inspectSettingsRepair(directory.path, compactRollback: true);
    expect(repair.action, SettingsRepairAction.trimRetainedArchive);
    await applySettingsRepair(directory.path, repair, compactRollback: true);
    expect(await settings.readAsBytes(), activeBytes);
    expect(await backup.length(), lessThan(backupSize));
    final checkDirectory = await directory.createTemp('readback-');
    await backup.copy('${checkDirectory.path}/settings.hive');
    final checked = await Hive.openBox<dynamic>('settings',
        path: checkDirectory.path, crashRecovery: false);
    expect(checked.toMap(), {'archiveOnly': 'backup value'});
  });

  test('normal startup will not create a fresh journal over a repair archive',
      () async {
    final bytes = [
      ...frame('app_update_ready', [255]),
      ...frame('Token', [0])
    ];
    await settings.writeAsBytes(bytes);
    final plan = await inspectSettingsRepair(directory.path);
    await applySettingsRepair(directory.path, plan);
    // Synthetic loss of the current primary must not silently create settings.
    await settings.delete();
    await expectLater(
        recoverSettingsJournal(directory.path, requireExplicitRepair: true),
        failsFor(SettingsReason.noPrimary));
    expect(await File('${settings.path}.pre-recovery').readAsBytes(), bytes);
    expect(await settings.exists(), isFalse);
  });

  test('CRC-valid malformed update status can be cleared by exact key only',
      () async {
    final bytes = [
      ...frame('Token', [4, 1, 0, 0, 0, 65]),
      ...frame('app_update_last_check', [0]),
      ...frame('app_update_ready', [255]),
      ...frame('accountState', [0]),
    ];
    await settings.writeAsBytes(bytes);
    final plan = await inspectSettingsRepair(directory.path);
    expect(plan.action, SettingsRepairAction.clearUpdateStatus);
    expect(plan.issue.detail, contains('downloaded app update status'));
    expect(await settings.readAsBytes(), bytes);
    await applySettingsRepair(directory.path, plan);
    final reopened =
        await Hive.openBox<dynamic>('settings', crashRecovery: false);
    expect(reopened.toMap(), {
      'Token': 'A',
      'accountState': null,
      'app_update_last_check': null,
    });
  });

  for (final protected in [
    'Token',
    'local-unread-v2:synthetic',
    'unknown:synthetic'
  ]) {
    test('blocks malformed protected or unknown value without revealing key',
        () async {
      final bytes = [
        ...frame('app_update_ready', [255]),
        ...frame(protected, [255])
      ];
      await settings.writeAsBytes(bytes);
      try {
        await inspectSettingsRepair(directory.path);
        fail('Inspection should have been blocked');
      } on SettingsIssue catch (issue) {
        expect(issue.reason, SettingsReason.valueEncoding);
        expect(issue.detail, isNot(contains(protected)));
      }
      expect(await settings.readAsBytes(), bytes);
    });
  }

  test('never attributes a checksum or truncated frame to a rebuildable entry',
      () async {
    final bytes = frame('app_update_ready', [255]);
    bytes[bytes.length - 1] ^= 1;
    await settings.writeAsBytes(bytes);
    await expectLater(inspectSettingsRepair(directory.path),
        failsFor(SettingsReason.checksum));
    final truncated = bytes.sublist(0, bytes.length - 2);
    await settings.writeAsBytes(truncated);
    await expectLater(inspectSettingsRepair(directory.path),
        failsFor(SettingsReason.truncatedFrame));
    expect(await settings.readAsBytes(), truncated);
  });

  test('pending restore and ambiguous companion are kept intact', () async {
    final bytes = frame('Token', [0]);
    await settings.writeAsBytes(bytes);
    final fence = File('${directory.path}/restore_control.hive');
    await fence.writeAsBytes(frame('pending', [3, 1]));
    await expectLater(inspectSettingsRepair(directory.path),
        failsFor(SettingsReason.pendingRestore));
    await fence.delete();
    final companion = File('${settings.path}c');
    await companion.writeAsBytes([44, 55]);
    await expectLater(inspectSettingsRepair(directory.path),
        failsFor(SettingsReason.ambiguousCompanion));
    expect(await companion.readAsBytes(), [44, 55]);
    expect(await settings.readAsBytes(), bytes);
  });

  test(
      'failed staged Hive decode blocks the clear button and preserves the original',
      () async {
    final bytes = [
      ...frame('app_update_ready', [255]),
      ...frame('Token', [4, 1, 0, 0, 0, 0xff])
    ];
    await settings.writeAsBytes(bytes);
    await expectLater(inspectSettingsRepair(directory.path),
        failsFor(SettingsReason.hiveDecode));
    expect(await settings.readAsBytes(), bytes);
    expect(await File('${settings.path}.pre-recovery').exists(), isFalse);
    await expectLater(inspectSettingsRepair(directory.path),
        failsFor(SettingsReason.hiveDecode));
  });

  test('rejects changed settings after confirmation and keeps the new bytes',
      () async {
    await settings.writeAsBytes(frame('app_update_ready', [255]));
    final plan = await inspectSettingsRepair(directory.path);
    final changed = [
      ...frame('app_update_ready', [255]),
      ...frame('Token', [0])
    ];
    await settings.writeAsBytes(changed);
    await expectLater(applySettingsRepair(directory.path, plan),
        failsFor(SettingsReason.changedSinceInspection));
    expect(await settings.readAsBytes(), changed);
  });

  test('a live record beyond the per-record limit does not offer trim',
      () async {
    final box = await Hive.openBox<dynamic>('settings',
        compactionStrategy: (_, __) => false);
    await box.put('Token', Uint8List(41 * 1024 * 1024));
    await box.close();
    await expectLater(inspectSettingsRepair(directory.path),
        failsFor(SettingsReason.recordLimit));
  });

  test('real competing writer blocks repair without reading malformed bytes',
      () async {
    final bytes = [0x22, 0x33];
    await settings.writeAsBytes(bytes);
    final root = Platform.environment['FLUTTER_ROOT'];
    final dart = root == null
        ? Platform.resolvedExecutable
        : '$root/bin/cache/dart-sdk/bin/dart';
    final lock = await Process.start(dart, [
      'run',
      'test/fixtures/hold_storage_lock.dart',
      '${directory.path}/.webexlite-storage-writer.lock',
    ]);
    try {
      expect(
          await lock.stdout
              .transform(utf8.decoder)
              .transform(const LineSplitter())
              .first
              .timeout(const Duration(seconds: 10)),
          'locked');
      await expectLater(inspectSettingsRepair(directory.path),
          failsFor(SettingsReason.writerBusy));
      expect(await settings.readAsBytes(), bytes);
    } finally {
      lock.kill();
      await lock.exitCode;
    }
  });

  test('real failed journal startup records reached milestones only', () async {
    StartupBreadcrumbs.clear();
    addTearDown(StartupBreadcrumbs.clear);
    await settings.writeAsBytes([0xAB, 0xCD]);
    await expectLater(
        app_storage.openStartupDatabases(directory: directory.path),
        throwsA(isA<StartupFailure>().having(
            (error) => error.settingsIssue?.reason,
            'failed step reason',
            SettingsReason.truncatedFrame)));
    expect(StartupBreadcrumbs.snapshot(), [
      StartupBreadcrumb.restoreControlOpened,
      StartupBreadcrumb.checkingSettings,
    ]);
    expect(await settings.readAsBytes(), [0xAB, 0xCD]);
  });

  Finder onScreenLog(String text) {
    return find.descendant(
      of: find.byType(ExpansionTile),
      matching: find.textContaining(text),
    );
  }

  Future<void> expandDetails(WidgetTester tester) async {
    final details = find.text('Details and logs');
    await tester.ensureVisible(details);
    await tester.tap(details);
    await tester.pumpAndSettle();
  }

  void useTallViewport(WidgetTester tester) {
    tester.view.physicalSize = const Size(700, 1400);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);
  }

  testWidgets(
      'known automatic failure shows ordered logs of observed settings steps',
      (tester) async {
    useTallViewport(tester);
    StartupBreadcrumbs.clear();
    addTearDown(StartupBreadcrumbs.clear);
    StartupBreadcrumbs.record(StartupBreadcrumb.writerAcquired);
    StartupBreadcrumbs.record(StartupBreadcrumb.restoreControlOpened);
    StartupBreadcrumbs.record(StartupBreadcrumb.checkingSettings);
    StartupBreadcrumbs.observeSettingsSize(467);
    const issue = SettingsIssue(
        SettingsStep.journalScan, SettingsReason.checksum,
        offset: 42);
    final original =
        StartupFailure.capture(StartupPhase.protectedSettings, issue)
            .withObservedBreadcrumbs();
    final received = StartupFailure.fromRecoveryParameters(
        original.recoveryParameters.split('/'));
    // The receiving route must be able to render from its arguments alone.
    StartupBreadcrumbs.clear();
    var directoryCalls = 0;
    await tester.pumpWidget(ReadOnlyStartupRecoveryApp(
      failure: received,
      repairDirectory: () async {
        directoryCalls++;
        return directory.path;
      },
    ));
    await tester.pumpAndSettle();
    await expandDetails(tester);
    expect(onScreenLog('Checking the settings journal.'), findsOneWidget);
    expect(onScreenLog('errorType=FormatException'), findsOneWidget);
    expect(onScreenLog('Step: journalScan'), findsOneWidget);
    expect(onScreenLog('Reason: checksum'), findsOneWidget);
    expect(onScreenLog('Frame offset: 42 bytes'), findsOneWidget);
    expect(onScreenLog('Observed settings journal size: 467 bytes.'),
        findsOneWidget);
    expect(onScreenLog('Settings journal checks passed.'), findsNothing);
    expect(directoryCalls, 0);
  });

  testWidgets(
      'unknown entry still has ordered visible logs without an inferred key',
      (tester) async {
    useTallViewport(tester);
    const problem = SettingsIssue(
        SettingsStep.admission, SettingsReason.valueEncoding,
        offset: 17, bytes: 18);
    final failure =
        StartupFailure.capture(StartupPhase.protectedSettings, problem);
    await tester.pumpWidget(ReadOnlyStartupRecoveryApp(failure: failure));
    await tester.pumpAndSettle();
    await expandDetails(tester);
    expect(onScreenLog('Reason: valueEncoding'), findsOneWidget);
    expect(onScreenLog('Frame offset: 17 bytes'), findsOneWidget);
    expect(onScreenLog('Entry:'), findsNothing);
    expect(find.text('Enter settings repair'), findsNothing);
  });

  testWidgets(
      'manual recovery shows a real empty state without any storage call',
      (tester) async {
    useTallViewport(tester);
    var directoryCalls = 0;
    await tester
        .pumpWidget(ReadOnlyStartupRecoveryApp(repairDirectory: () async {
      directoryCalls++;
      throw StateError('private diagnostics must not appear');
    }));
    await tester.pumpAndSettle();
    await expandDetails(tester);
    expect(onScreenLog('errorType'), findsNothing);
    expect(directoryCalls, 0);

    await tester.ensureVisible(find.text('Enter settings repair'));
    await tester.tap(find.text('Enter settings repair'));
    await tester.pumpAndSettle();
    expect(onScreenLog('No diagnostics recorded.'), findsOneWidget);
    expect(directoryCalls, 0);
    await tester.tap(find.text('Inspect settings journal'));
    await tester.pumpAndSettle();
    expect(onScreenLog('Settings repair inspection is unavailable.'),
        findsOneWidget);
    expect(find.textContaining('private diagnostics'), findsNothing);
    expect(directoryCalls, 1);
    await tester.pageBack();
    await tester.pumpAndSettle();
    expect(onScreenLog('Settings repair inspection is unavailable.'),
        findsOneWidget);
  });

  testWidgets('repair result remains in Logs after returning to recovery',
      (tester) async {
    useTallViewport(tester);
    final original = [
      ...frame('app_update_ready', [255]),
      ...frame('Token', [0])
    ];
    await tester.runAsync(() => settings.writeAsBytes(original));
    await tester.pumpWidget(ReadOnlyStartupRecoveryApp(
      repairDirectory: () async => directory.path,
    ));
    await tester.pumpAndSettle();
    await expandDetails(tester);
    await tester.ensureVisible(find.text('Enter settings repair'));
    await tester.tap(find.text('Enter settings repair'));
    await tester.pumpAndSettle();
    await tester.runAsync(() async {
      await tester.tap(find.text('Inspect settings journal'));
      for (var i = 0;
          i < 150 && onScreenLog('inspection completed').evaluate().isEmpty;
          i++) {
        await Future<void>.delayed(const Duration(milliseconds: 10));
        await tester.pump();
      }
    });
    expect(onScreenLog('inspection completed'), findsOneWidget);
    final clear = find.text('Clear downloaded update status');
    await tester.tap(clear);
    await tester.pumpAndSettle();
    await tester.runAsync(() async {
      await tester.tap(clear.last);
      for (var i = 0;
          i < 150 && onScreenLog('status cleared').evaluate().isEmpty;
          i++) {
        await Future<void>.delayed(const Duration(milliseconds: 10));
        await tester.pump();
      }
    });
    await tester.pumpAndSettle();
    expect(onScreenLog('Downloaded update status cleared.'), findsOneWidget);
    await tester.pageBack();
    await tester.pumpAndSettle();
    expect(onScreenLog('Downloaded update status cleared.'), findsOneWidget);
    expect(
        await tester
            .runAsync(File('${settings.path}.pre-recovery').readAsBytes),
        original);
  });

  testWidgets(
      'automatic details round-trip without reading storage on recovery',
      (tester) async {
    const issue = SettingsIssue(
        SettingsStep.journalScan, SettingsReason.checksum,
        offset: 42);
    final original =
        StartupFailure.capture(StartupPhase.protectedSettings, issue);
    final transmitted = StartupFailure.fromRecoveryParameters(
        original.recoveryParameters.split('/'));
    expect(transmitted.settingsIssue?.offset, 42);
    expect(
        StartupFailure.fromRecoveryParameters(
            ['protectedSettings', 'storage', 'private-path']).phase,
        StartupPhase.readOnlyRecovery);
    var calls = 0;
    await tester.pumpWidget(ReadOnlyStartupRecoveryApp(
        failure: transmitted,
        repairDirectory: () async {
          calls++;
          throw StateError('No directory in widget test');
        }));
    await tester.pumpAndSettle();
    await expandDetails(tester);
    expect(find.textContaining('Journal integrity could not be verified'),
        findsOne);
    expect(calls, 0);
    await tester.ensureVisible(find.text('Enter settings repair'));
    await tester.tap(find.text('Enter settings repair'));
    await tester.pumpAndSettle();
    expect(calls, 0);
    expect(find.text('Clear downloaded update status'), findsNothing);
    await tester.tap(find.text('Inspect settings journal'));
    await tester.pumpAndSettle();
    expect(calls, 1);
  });
}
