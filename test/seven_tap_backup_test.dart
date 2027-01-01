import 'package:flutter/foundation.dart';
import 'package:webexlite/core/theme/material_compat.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:webexlite/custom/widgets/database_backup_dialog.dart';
import 'package:webexlite/screens/login_page/login_controller.dart';
import 'package:webexlite/screens/login_page/login_page.dart';

import 'redesign_login_test.dart' show MemoryLoginGateway;

const _enabled = kDebugMode &&
    bool.fromEnvironment('WEBEXLITE_DEVELOPER_BACKUP', defaultValue: true);

void main() {
  test('non-debug builds cannot enable the developer backup shortcut', () {
    expect(
      developerBackupShortcutEnabled(debugMode: false, featureEnabled: true),
      isFalse,
    );
    expect(
      developerBackupShortcutEnabled(debugMode: false, featureEnabled: false),
      isFalse,
    );
  });

  test('debug builds still respect the developer backup feature flag', () {
    expect(
      developerBackupShortcutEnabled(debugMode: true, featureEnabled: true),
      isTrue,
    );
    expect(
      developerBackupShortcutEnabled(debugMode: true, featureEnabled: false),
      isFalse,
    );
  });

  for (final width in [390.0, 1200.0]) {
    testWidgets('seven wordmark taps open backup at ${width.toInt()}px',
        (tester) async {
      tester.view.physicalSize = Size(width, 900);
      tester.view.devicePixelRatio = 1;
      addTearDown(tester.view.resetPhysicalSize);
      addTearDown(tester.view.resetDevicePixelRatio);
      final controller = LoginController(gateway: MemoryLoginGateway());
      addTearDown(controller.dispose);
      await tester
          .pumpWidget(MaterialApp(home: LoginPage(controller: controller)));

      for (var i = 0; i < 6; i++) {
        await tester.tap(find.text('WebexLite'));
        await tester.pump(const Duration(milliseconds: 40));
      }
      expect(find.byType(DatabaseBackupDialog), findsNothing);
      await tester.tap(find.text('WebexLite'));
      await tester.pumpAndSettle();
      expect(find.byType(DatabaseBackupDialog),
          _enabled ? findsOneWidget : findsNothing);
      if (_enabled) {
        expect(find.text('Export ZIP'), findsOneWidget);
        expect(find.text('Import ZIP'), findsOneWidget);
        await tester.tap(find.text('Close'));
        await tester.pumpAndSettle();
      }
    });
  }

  testWidgets('rapid taps anywhere across the brand share one sequence',
      (tester) async {
    final controller = LoginController(gateway: MemoryLoginGateway());
    addTearDown(controller.dispose);
    await tester
        .pumpWidget(MaterialApp(home: LoginPage(controller: controller)));
    final icon = find.byIcon(Icons.forum_rounded);
    final wordmark = find.text('WebexLite');
    final gap =
        Offset(tester.getRect(wordmark).left - 5, tester.getCenter(icon).dy);

    // No frame delays between taps: real fast taps must not need an animation
    // to finish, and the visible logo's gap must not discard a tap.
    for (var i = 0; i < 2; i++) {
      await tester.tap(icon);
      await tester.tapAt(gap);
      await tester.tap(wordmark);
    }
    expect(find.byType(DatabaseBackupDialog), findsNothing);
    await tester.tap(icon);
    await tester.pumpAndSettle();
    expect(find.byType(DatabaseBackupDialog),
        _enabled ? findsOneWidget : findsNothing);
    if (_enabled) {
      await tester.tap(find.text('Close'));
      await tester.pumpAndSettle();
      await tester.tap(wordmark);
      await tester.pumpAndSettle();
      expect(find.byType(DatabaseBackupDialog), findsNothing);
    }
    await tester.pumpWidget(const SizedBox());
  });
}
