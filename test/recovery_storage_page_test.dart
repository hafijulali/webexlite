import 'dart:io';

import 'package:webexlite/core/theme/material_compat.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:webexlite/core/services/android_storage_budget.dart';
import 'package:webexlite/core/services/startup_failure.dart';
import 'package:webexlite/main.dart';

void main() {
  const previous = AndroidStorageUsage({
    'Database files': 120,
    'Backups, rollback and staged data': 80
  }, {
    'settings': 120
  }, [], partial: false);

  for (final automatic in [false, true]) {
    testWidgets('Manage storage is reachable in automatic=$automatic recovery',
        (tester) async {
      await tester.binding.setSurfaceSize(const Size(900, 1200));
      addTearDown(() => tester.binding.setSurfaceSize(null));
      var reads = 0;
      var reclaims = 0;
      await tester.pumpWidget(ReadOnlyStartupRecoveryApp(
        failure: automatic
            ? StartupFailure.capture(
                StartupPhase.protectedSettings, const FormatException())
            : const StartupFailure.readOnlyRecovery(),
        storageOperations: (
          inspect: () async {
            reads++;
            return previous;
          },
          reclaim: (_) async {
            reclaims++;
            return const AndroidStorageReclaim(previous, previous, 0, 0);
          },
        ),
      ));
      expect(reads, 0);
      await tester.tap(find.text('Details and logs'));
      await tester.pumpAndSettle();
      expect(find.text('Manage storage'), findsOneWidget);
      await tester.tap(find.text('Manage storage'));
      await tester.pumpAndSettle();
      expect(reads, 1);
      expect(reclaims, 0);
      expect(find.text('Measured app files: 200 bytes'), findsOneWidget);
      expect(find.text('Estimated reclaimable: 0 bytes'), findsOneWidget);
      expect(find.text('settings: 120 bytes'), findsOneWidget);
      expect(
          tester
              .widget<OutlinedButton>(
                  find.widgetWithText(OutlinedButton, 'Free up space'))
              .onPressed,
          isNull);
    });
  }
  for (final busy in [false, true]) {
    testWidgets('explicit cleanup confirmation, cancellation and busy=$busy',
        (tester) async {
      await tester.binding.setSurfaceSize(const Size(900, 1200));
      addTearDown(() => tester.binding.setSurfaceSize(null));
      final preview = await tester.runAsync(() async {
        final root = await Directory.systemTemp.createTemp('recovery-panel-');
        try {
          final dir = await Directory('${root.path}/updates').create();
          final update =
              File('${dir.path}/12345678-0000-4000-8000-000000000000.apk');
          await update.writeAsBytes(List.filled(19, 0));
          await update.setLastModified(
              DateTime.now().subtract(const Duration(days: 8)));
          return await AndroidStorageBudget([root.path],
                  updateDirectory: dir.path)
              .inspect();
        } finally {
          await root.delete(recursive: true);
        }
      });
      var reclaims = 0;
      await tester.pumpWidget(ReadOnlyStartupRecoveryApp(
        storageOperations: (
          inspect: () async => preview!,
          reclaim: (confirmed) async {
            reclaims++;
            if (busy) throw StorageOwnershipFailure(conflict: true);
            return const AndroidStorageReclaim(previous, previous, 0, 1);
          },
        ),
      ));
      await tester.tap(find.text('Details and logs'));
      await tester.pumpAndSettle();
      await tester.tap(find.text('Manage storage'));
      await tester.pumpAndSettle();
      await tester.tap(find.text('Free up space'));
      await tester.pumpAndSettle();
      expect(find.textContaining('Downloaded installers: 1'), findsOneWidget);
      await tester.tap(find.text('Cancel'));
      await tester.pumpAndSettle();
      expect(reclaims, 0);
      await tester.tap(find.text('Free up space'));
      await tester.pumpAndSettle();
      await tester.tap(find.text('Remove update files'));
      await tester.pumpAndSettle();
      expect(reclaims, 1);
      final outcome = busy ? 'Storage is busy' : 'Net bytes freed: 0';
      expect(find.textContaining(outcome), findsOneWidget);
      await tester.pageBack();
      await tester.pumpAndSettle();
      expect(find.textContaining(outcome), findsOneWidget);
    });
  }
}
