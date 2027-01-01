import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:webexlite/core/theme/material_compat.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:flutter/services.dart';
import 'package:webexlite/core/services/account_platform.dart' as platform;
import 'package:webexlite/core/services/automatic_database_recovery.dart';
import 'package:webexlite/core/services/settings_journal_recovery.dart';
import 'package:webexlite/core/services/database_backup_app.dart';
import 'package:webexlite/main.dart' as app;
import 'package:webexlite/core/services/startup_failure.dart';
import 'package:webexlite/screens/recovery_page/recovery_page.dart';

class _ReadyStartupBackup extends Fake implements DatabaseBackupOperations {
  @override
  bool get canImport => true;
}

class _ForbiddenStartupBackup extends Fake implements DatabaseBackupOperations {
  @override
  bool get canImport => throw StateError('Recovery must not inspect backup');
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  for (final state in ['malformed', 'inaccessible', 'locked']) {
    testWidgets('automatic handoff from $state storage skips app services',
        (tester) async {
      final directory = (await tester.runAsync(
          () => Directory.systemTemp.createTemp('webex-auto-recovery-')))!;
      final settings = File('${directory.path}/settings.hive');
      final bytes = [0xff, 0x00, 0x17, 0x80];
      await tester.runAsync(() => settings.writeAsBytes(bytes));
      const paths = MethodChannel('plugins.flutter.io/path_provider');
      final messenger = tester.binding.defaultBinaryMessenger;
      final inaccessiblePath = '${settings.path}/not-a-directory';
      messenger.setMockMethodCallHandler(
          paths,
          (_) async =>
              state == 'inaccessible' ? inaccessiblePath : directory.path);
      final lockFile = File('${directory.path}/.webexlite-storage-writer.lock');
      Process? lock;
      final admitted = Completer<Widget>();
      var handoffs = 0;
      var storageCalls = 0;
      var serviceCalls = 0;
      try {
        if (state == 'locked') {
          final flutter = Platform.environment['FLUTTER_ROOT'];
          final dart = flutter == null
              ? Platform.resolvedExecutable
              : '$flutter/bin/cache/dart-sdk/bin/dart';
          lock = await tester.runAsync(() => Process.start(dart,
              ['run', 'test/fixtures/hold_storage_lock.dart', lockFile.path]));
          expect(
              await tester.runAsync(() => lock!.stdout
                  .transform(utf8.decoder)
                  .transform(const LineSplitter())
                  .first
                  .timeout(const Duration(seconds: 10))),
              'locked');
        }
        await tester.pumpWidget(app.AppBootstrap(
          initialize: () {
            storageCalls++;
            return admitted.future;
          },
          initializeOptional: () async {
            serviceCalls++;
          },
          initializeAfterStartup: () async {
            serviceCalls++;
          },
          automaticRecovery: AutomaticDatabaseRecovery(() async {
            handoffs++;
          }),
          startupBackup: _ForbiddenStartupBackup(),
        ));
        final error = (await tester.runAsync(() async {
          try {
            if (state == 'malformed') {
              await startupPhase(StartupPhase.protectedSettings,
                  () => recoverSettingsJournal(directory.path));
            } else {
              await startupPhase(
                  StartupPhase.ownership, platform.acquireStorageOwnership);
            }
          } catch (error) {
            return error;
          }
          return null;
        }))!;
        expect(error, isA<StartupFailure>());
        if (state == 'locked') {
          expect((error as StartupFailure).kind,
              StartupFailureKind.ownershipConflict);
        }
        admitted.completeError(error);
        await tester.pump();
        expect(handoffs, 1);
        expect(serviceCalls, 0);
        expect(storageCalls, 1);

        // Represent the native host mounting a fresh recovery engine.
        await tester.pumpWidget(app.selectStartupAppForRoute(
          app.readOnlyStartupRecoveryRoute,
          normal: () {
            storageCalls++;
            return const SizedBox();
          },
          readOnlyRecovery: () => const app.ReadOnlyStartupRecoveryApp(),
        ));
        await tester.pumpAndSettle();
        expect(
            find.textContaining('has not opened or read your local'), findsOne);
        expect(storageCalls, 1);
        expect(serviceCalls, 0);
        expect(await tester.runAsync(settings.readAsBytes), bytes);
        if (lock != null) {
          expect(await tester.runAsync(lockFile.exists), isTrue);
        }
      } finally {
        if (lock != null) {
          final holder = lock;
          await tester.runAsync(() async {
            holder.kill();
            await holder.exitCode;
          });
        }
        if (state != 'malformed') {
          await tester.runAsync(platform.releaseStorageOwnership);
        }
        messenger.setMockMethodCallHandler(paths, null);
        await tester.runAsync(() => directory.delete(recursive: true));
      }
    });
  }

  testWidgets('normal Android initialization still starts optional services',
      (tester) async {
    var handoffs = 0;
    var services = 0;
    await tester.pumpWidget(app.AppBootstrap(
      initialize: () async => const MaterialApp(home: Text('Ready inbox')),
      initializeOptional: () async {
        services++;
      },
      initializeAfterStartup: () async {
        services++;
      },
      automaticRecovery: AutomaticDatabaseRecovery(() async {
        handoffs++;
      }),
    ));
    await tester.pumpAndSettle();
    expect(find.text('Ready inbox'), findsOne);
    expect(services, 2);
    expect(handoffs, 0);
  });

  test('the Android recovery route is selected before normal bootstrap', () {
    var normalBuilds = 0;
    var recoveryBuilds = 0;
    final selected = app.selectStartupAppForRoute(
      app.readOnlyStartupRecoveryRoute,
      normal: () {
        normalBuilds++;
        return const SizedBox();
      },
      readOnlyRecovery: () {
        recoveryBuilds++;
        return const app.ReadOnlyStartupRecoveryApp();
      },
    );

    expect(app.isReadOnlyStartupRecoveryRoute(app.readOnlyStartupRecoveryRoute),
        isTrue);
    expect(selected, isA<app.ReadOnlyStartupRecoveryApp>());
    expect(normalBuilds, 0);
    expect(recoveryBuilds, 1);
  });

  testWidgets('manual recovery from the Android route is clear and usable',
      (tester) async {
    tester.view.physicalSize = const Size(320, 430);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);
    var normalStarts = 0;
    var repairCalls = 0;
    var closes = 0;
    final route = Uri(
        path: app.readOnlyStartupRecoveryRoute,
        queryParameters: {'build': '0.2.8+4032'}).toString();
    tester.binding.platformDispatcher.defaultRouteNameTestValue = route;
    addTearDown(
        tester.binding.platformDispatcher.clearDefaultRouteNameTestValue);
    await tester.pumpWidget(app.selectStartupAppForRoute(
      route,
      normal: () {
        normalStarts++;
        return const SizedBox();
      },
      readOnlyRecovery: () => app.ReadOnlyStartupRecoveryApp.fromRoute(
        route,
        repairDirectory: () async {
          repairCalls++;
          throw StateError('test would require explicit inspection');
        },
        closeRecovery: () async {
          closes++;
        },
      ),
    ));
    await tester.pumpAndSettle();
    expect(find.text('Read-only recovery'), findsOneWidget);
    expect(find.textContaining('has not opened or read your local databases'),
        findsOneWidget);
    expect(find.text('WebexLite could not start safely'), findsNothing);
    expect(find.text('No diagnostics recorded.'), findsOneWidget);

    await tester.ensureVisible(find.text('Details'));
    await tester.tap(find.text('Details'));
    await tester.pumpAndSettle();
    expect(find.textContaining('Version: 0.2.8+4032'), findsOneWidget);
    expect(find.textContaining('NotAttempted'), findsNothing);
    expect(find.textContaining('kind=storage'), findsNothing);

    final scrollable =
        tester.state<ScrollableState>(find.byType(Scrollable).first);
    expect(scrollable.position.maxScrollExtent, greaterThan(0));
    await tester.drag(
        find.byType(SingleChildScrollView), const Offset(0, -250));
    await tester.pumpAndSettle();
    await tester.ensureVisible(find.text('Recovery Guidance'));
    await tester.tap(find.text('Recovery Guidance'));
    await tester.pumpAndSettle();
    expect(find.textContaining('Any change requires separate confirmation.'),
        findsOneWidget);

    await tester.ensureVisible(find.text('Enter settings repair'));
    await tester.tap(find.text('Enter settings repair'));
    await tester.pumpAndSettle();
    expect(find.text('Settings repair'), findsOneWidget);
    expect(find.text('Inspect settings journal'), findsOneWidget);
    expect(repairCalls, 0);
    await tester.pageBack();
    await tester.pumpAndSettle();
    await tester.ensureVisible(find.text('Close recovery'));
    await tester.tap(find.text('Close recovery'));
    await tester.pumpAndSettle();
    expect(closes, 1);
    expect(normalStarts, 0);
    expect(repairCalls, 0);
    expect(tester.takeException(), isNull);
  });

  testWidgets('automatic error stays in Logs with installed build metadata',
      (tester) async {
    final failure = StartupFailure.capture(StartupPhase.protectedSettings,
        const FormatException('private exception payload'));
    final route = Uri(
        path:
            '${app.readOnlyStartupRecoveryRoute}/${failure.recoveryParameters}',
        queryParameters: {'build': '0.2.8+4032'}).toString();
    await tester.pumpWidget(app.ReadOnlyStartupRecoveryApp.fromRoute(route));
    await tester.pumpAndSettle();
    final logs = find.ancestor(
        of: find.text('Logs'), matching: find.byType(ExpansionTile));
    final details = find.ancestor(
        of: find.text('Details'), matching: find.byType(ExpansionTile));
    expect(tester.getTopLeft(find.text('Details')).dy,
        lessThan(tester.getTopLeft(find.text('Logs')).dy));
    expect(tester.getTopLeft(find.text('Logs')).dy,
        lessThan(tester.getTopLeft(find.text('Recovery Guidance')).dy));
    expect(
        find.descendant(
            of: logs,
            matching: find.textContaining('errorType=FormatException')),
        findsOneWidget);
    expect(find.textContaining('private exception payload'), findsNothing);
    expect(find.text('No diagnostics recorded.'), findsNothing);
    await tester.ensureVisible(find.text('Details'));
    await tester.tap(find.text('Details'));
    await tester.pumpAndSettle();
    expect(
        find.descendant(
            of: details, matching: find.textContaining('Version: 0.2.8+4032')),
        findsOneWidget);
    expect(
        find.descendant(
            of: details, matching: find.textContaining('errorType')),
        findsNothing);
  });

  test('recovery rejects unavailable or malformed Android package labels', () {
    final empty = app.ReadOnlyStartupRecoveryApp.fromRoute(
        app.readOnlyStartupRecoveryRoute);
    final invalid = app.ReadOnlyStartupRecoveryApp.fromRoute(
        '${app.readOnlyStartupRecoveryRoute}?build=unverified%20label');
    expect(empty.buildLabel, isNull);
    expect(invalid.buildLabel, isNull);
    expect(empty.failure.hasDiagnostic, isFalse);
  });

  testWidgets('read-only recovery skips unavailable storage and a real writer',
      (tester) async {
    final directory = await tester
        .runAsync(() => Directory.systemTemp.createTemp('webex-recovery-'));
    if (directory == null) fail('Could not create synthetic test directory.');
    final dataFile = File('${directory.path}/settings.hive');
    final original = <int>[0xff, 0x00, 0x17, 0x80];
    await tester.runAsync(() => dataFile.writeAsBytes(original));
    final lockFile = File('${directory.path}/owner.lock');
    final flutterRoot = Platform.environment['FLUTTER_ROOT'];
    final dart = flutterRoot == null
        ? Platform.resolvedExecutable
        : '$flutterRoot/bin/cache/dart-sdk/bin/dart';
    Process? lockProcess;
    var storageCalls = 0;
    var serviceCalls = 0;
    try {
      lockProcess = await tester.runAsync(() => Process.start(dart,
          ['run', 'test/fixtures/hold_storage_lock.dart', lockFile.path]));
      final lockReady = await tester.runAsync(() => lockProcess!.stdout
          .transform(utf8.decoder)
          .transform(const LineSplitter())
          .first
          .timeout(const Duration(seconds: 10)));
      expect(lockReady, 'locked');
      await tester.pumpWidget(app.selectStartupAppForRoute(
        app.readOnlyStartupRecoveryRoute,
        normal: () => app.AppBootstrap(
          initialize: () async {
            storageCalls++;
            return const SizedBox();
          },
          initializeOptional: () async {
            serviceCalls++;
          },
          initializeAfterStartup: () async {
            serviceCalls++;
          },
        ),
        readOnlyRecovery: () => const app.ReadOnlyStartupRecoveryApp(),
      ));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 100));

      expect(find.textContaining('has not opened or read your local'),
          findsOneWidget);
      expect(find.text('Starting WebexLite…'), findsNothing);
      expect(find.text('Retry'), findsNothing);
      expect(find.text('Reset local data'), findsNothing);
      expect(find.text('Import backup'), findsNothing);
      expect(find.text('Export backup'), findsNothing);
      expect(storageCalls, 0);
      expect(serviceCalls, 0);
      expect(await tester.runAsync(dataFile.readAsBytes), original);
      expect(
          await tester.runAsync(
              () => File('${directory.path}/unavailable/rooms.hive').exists()),
          isFalse);
    } finally {
      if (lockProcess != null) {
        await tester.runAsync(() async {
          final process = lockProcess!;
          process.kill();
          await process.exitCode;
        });
      }
      await tester.runAsync(() => directory.delete(recursive: true));
    }
  });

  testWidgets('update work starts after usable UI and cannot block it',
      (tester) async {
    final application = Completer<Widget>();
    final updates = Completer<void>();
    var calls = 0;
    var sawApplication = false;
    await tester.pumpWidget(app.AppBootstrap(
      initialize: () => application.future,
      initializeAfterStartup: () {
        calls++;
        sawApplication = find.text('Ready inbox').evaluate().isNotEmpty;
        return updates.future;
      },
    ));
    expect(calls, 0);
    application.complete(const MaterialApp(home: Text('Ready inbox')));
    await tester.pump();
    await tester.pump();
    expect(calls, 1);
    expect(sawApplication, isTrue);
    expect(find.text('Ready inbox'), findsOneWidget);
    updates.completeError(StateError('synthetic updater failure'));
    await tester.pump();
    expect(tester.takeException(), isNull);
    expect(find.text('Ready inbox'), findsOneWidget);
  });

  testWidgets('startup failure never starts automatic updates', (tester) async {
    var calls = 0;
    await tester.pumpWidget(app.AppBootstrap(
      initialize: () async => throw StateError('synthetic startup failure'),
      initializeAfterStartup: () async {
        calls++;
      },
    ));
    await tester.pumpAndSettle();
    expect(calls, 0);
  });

  testWidgets('the exception screen exposes backup when storage is available',
      (tester) async {
    await tester.pumpWidget(app.AppBootstrap(
      initialize: () async => throw StartupFailure.capture(
          StartupPhase.legacyDatabase, const FormatException()),
      startupBackup: _ReadyStartupBackup(),
    ));
    await tester.pumpAndSettle();
    final screen =
        tester.widget<StartupFailureApp>(find.byType(StartupFailureApp));
    expect(screen.openImportData, isNotNull);
    expect(screen.openExportData, isNotNull);
    expect(screen.backupUnavailableGuidance, isNull);
  });

  testWidgets('the exception screen blocks backup after an ownership failure',
      (tester) async {
    await tester.pumpWidget(app.AppBootstrap(
      initialize: () async => throw StorageOwnershipFailure(conflict: true),
      startupBackup: _ReadyStartupBackup(),
    ));
    await tester.pumpAndSettle();
    final screen =
        tester.widget<StartupFailureApp>(find.byType(StartupFailureApp));
    expect(screen.onImportBackup, isNull);
    expect(screen.onExportBackup, isNull);
    expect(screen.openImportData, isNotNull);
    expect(screen.openExportData, isNotNull);
    expect(screen.backupUnavailableGuidance, contains('protected storage'));
  });

  testWidgets('paints startup before initialization and keeps it until ready',
      (tester) async {
    final ready = Completer<Widget>();
    var calls = 0;
    await tester.pumpWidget(app.AppBootstrap(initialize: () {
      calls++;
      expect(find.text('Starting WebexLite…'), findsOneWidget);
      return ready.future;
    }));

    expect(find.text('Starting WebexLite…'), findsOneWidget);
    expect(calls, 1);
    await tester.pump(const Duration(seconds: 1));
    expect(find.text('Starting WebexLite…'), findsOneWidget);
    expect(calls, 1);

    ready.complete(const MaterialApp(home: Text('Inbox ready')));
    await tester.pump();
    expect(find.text('Inbox ready'), findsOneWidget);
  });

  testWidgets('optional initialization cannot hold up the inbox',
      (tester) async {
    final optional = Completer<void>();
    var optionalCalls = 0;
    await tester.pumpWidget(app.AppBootstrap(
      initialize: () async => const MaterialApp(home: Text('Inbox ready')),
      initializeOptional: () {
        optionalCalls++;
        return optional.future;
      },
    ));
    await tester.pump();
    expect(find.text('Inbox ready'), findsOneWidget);
    expect(optionalCalls, 1);
    optional.completeError(StateError('synthetic optional failure'));
    await tester.pump();
    expect(tester.takeException(), isNull);
    expect(find.text('Inbox ready'), findsOneWidget);
  });

  testWidgets('startup failure stays safe without automatic retry',
      (tester) async {
    var calls = 0;
    await tester.pumpWidget(app.AppBootstrap(initialize: () async {
      calls++;
      throw StateError('synthetic startup failure');
    }));
    await tester.pump();
    expect(find.textContaining('could not start safely'), findsOneWidget);
    await tester.pump(const Duration(seconds: 2));
    expect(calls, 1);
    expect(tester.takeException(), isNull);
  });

  testWidgets('an unknown startup error does not claim another instance exists',
      (tester) async {
    await tester.pumpWidget(app.AppBootstrap(initialize: () async {
      throw StateError('synthetic-private-value');
    }));
    await tester.pump();
    expect(find.textContaining('Close other WebexLite windows'), findsNothing);
    expect(find.textContaining('synthetic-private-value'), findsNothing);
    expect(find.text('Details'), findsOneWidget);
    expect(find.text('Exit'), findsOneWidget);
  });

  testWidgets('explicit pre-storage failure can retry without resetting data',
      (tester) async {
    var calls = 0;
    await tester.pumpWidget(app.AppBootstrap(initialize: () async {
      if (++calls == 1) {
        throw StartupFailure.capture(
            StartupPhase.logging, StateError('synthetic'),
            retrySafe: true);
      }
      return const MaterialApp(home: Text('Recovered inbox'));
    }));
    await tester.pumpAndSettle();
    expect(calls, 1);
    await tester.tap(find.text('Retry'));
    await tester.pumpAndSettle();
    expect(calls, 2);
    expect(find.text('Recovered inbox'), findsOneWidget);
  });

  testWidgets('a late logging failure never exposes in-process Retry',
      (tester) async {
    await tester.pumpWidget(app.AppBootstrap(initialize: () async {
      throw StartupFailure.capture(
          StartupPhase.logging, StateError('synthetic-after-storage'));
    }));
    await tester.pumpAndSettle();
    expect(find.text('Retry'), findsNothing);
    expect(
        find.textContaining('initialize application logging'), findsOneWidget);
  });

  testWidgets('late startup completion cannot remount a disposed bootstrap',
      (tester) async {
    final ready = Completer<Widget>();
    await tester.pumpWidget(app.AppBootstrap(initialize: () => ready.future));
    await tester.pumpWidget(const SizedBox());
    ready.complete(const MaterialApp(home: Text('Stale inbox')));
    await tester.pump();
    expect(find.text('Stale inbox'), findsNothing);
    expect(tester.takeException(), isNull);
  });
}
