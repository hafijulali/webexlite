import 'package:webexlite/core/theme/material_compat.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:webexlite/core/services/startup_failure.dart';
import 'package:webexlite/screens/recovery_page/recovery_page.dart';

void main() {
  const platforms = TargetPlatformVariant({
    TargetPlatform.android,
    TargetPlatform.macOS,
  });

  Future<void> mount(WidgetTester tester,
      {bool retry = false,
      Future<void> Function()? onExit,
      Future<void> Function()? onReset,
      Future<void> Function()? onRetry,
      StartupFailure? failure}) async {
    await tester.pumpWidget(StartupFailureApp(
      failure: failure ??
          StartupFailure.capture(
              StartupPhase.accountCatalog, StateError('synthetic-secret')),
      onExit: onExit,
      onReset: onReset,
      onRetry: retry ? onRetry : null,
      reopenGuidance: 'Close this app, then reopen it.',
      loadBuildLabel: () async => '0.0.0+1',
    ));
    await tester.pumpAndSettle();
  }

  testWidgets('safe details expand and copy only phase, type and build',
      (tester) async {
    Map? copied;
    tester.binding.defaultBinaryMessenger
        .setMockMethodCallHandler(SystemChannels.platform, (call) async {
      if (call.method == 'Clipboard.setData') copied = call.arguments as Map;
      return null;
    });
    addTearDown(() => tester.binding.defaultBinaryMessenger
        .setMockMethodCallHandler(SystemChannels.platform, null));
    await mount(tester);
    expect(find.textContaining('Another WebexLite'), findsNothing);
    expect(find.textContaining('synthetic-secret'), findsNothing);
    await tester.ensureVisible(find.text('Details and logs'));
    await tester.tap(find.text('Details and logs'));
    await tester.pumpAndSettle();
    final details = find.ancestor(
        of: find.text('Details and logs'), matching: find.byType(ExpansionTile));
    expect(
        find.descendant(
            of: details, matching: find.textContaining('phase=accountCatalog')),
        findsOneWidget);
    await tester.tap(find.text('Copy diagnostics'));
    await tester.pumpAndSettle();
    expect(copied?['text'], contains('errorType=StateError'));
    expect(copied?['text'], contains('0.0.0+1'));
    expect(copied?['text'], isNot(contains('synthetic-secret')));
  }, variant: platforms);

  testWidgets('reset cancel and unconfirmed dialog never erase data',
      (tester) async {
    var resets = 0;
    await mount(tester, onReset: () async {
      resets++;
    });
    await tester.tap(find.text('Reset local data'));
    await tester.pumpAndSettle();
    expect(find.textContaining('saved accounts'), findsWidgets);
    final confirm = find.widgetWithText(FilledButton, 'Reset local data');
    expect(tester.widget<FilledButton>(confirm).onPressed, isNull);
    await tester.tap(find.text('Cancel'));
    await tester.pumpAndSettle();
    expect(resets, 0);
    await tester.tap(find.text('Reset local data'));
    await tester.pumpAndSettle();
    await tester.enterText(find.byType(TextField), 'RESET');
    await tester.pump();
    await tester.tap(find.widgetWithText(FilledButton, 'Reset local data'));
    await tester.pumpAndSettle();
    expect(resets, 1);
  }, variant: platforms);

  testWidgets('Exit invokes exactly one requested action', (tester) async {
    var exits = 0;
    await mount(tester, onExit: () async {
      exits++;
    });
    await tester.tap(find.text('Exit'));
    await tester.pumpAndSettle();
    expect(exits, 1);
  }, variant: platforms);

  testWidgets(
      'footer keeps Exit left and groups the other actions on the right',
      (tester) async {
    tester.platformDispatcher.textScaleFactorTestValue = 0.8;
    addTearDown(tester.platformDispatcher.clearTextScaleFactorTestValue);
    await tester.pumpWidget(StartupFailureApp(
      failure: StartupFailure.capture(
          StartupPhase.accountCatalog, StateError('synthetic')),
      onExit: () async {},
      onRetry: () async {},
      openReadOnlyOnline: (_) {},
      reopenGuidance: 'Close and reopen.',
      loadBuildLabel: () async => '0.0.0+1',
    ));
    await tester.pumpAndSettle();
    final exit = tester.getRect(find.widgetWithText(OutlinedButton, 'Exit'));
    final retry = tester.getRect(find.widgetWithText(OutlinedButton, 'Retry'));
    final signIn =
        tester.getRect(find.widgetWithText(FilledButton, 'Sign in again'));
    expect(exit.center.dy, closeTo(retry.center.dy, 1));
    expect(retry.center.dy, closeTo(signIn.center.dy, 1));
    expect(retry.left - exit.right, greaterThan(signIn.left - retry.right));
    expect(signIn.left - retry.right, closeTo(12, 1));

    await tester.binding.setSurfaceSize(const Size(320, 600));
    addTearDown(() => tester.binding.setSurfaceSize(null));
    await tester.pumpAndSettle();
    expect(tester.takeException(), isNull);
  });

  testWidgets('backup controls call only wired callbacks and show limits',
      (tester) async {
    var imports = 0;
    var exports = 0;
    await tester.pumpWidget(StartupFailureApp(
      failure: StartupFailure.capture(
          StartupPhase.accountCatalog, StateError('synthetic')),
      onImportBackup: (_) async => imports++,
      onExportBackup: (_) async => exports++,
      backupUnavailableGuidance:
          'Backup unavailable while protected data is unreadable.',
      reopenGuidance: 'Close and reopen.',
      loadBuildLabel: () async => '0.0.0+1',
    ));
    await tester.pumpAndSettle();
    await tester.tap(find.text('Details and logs'));
    await tester.pumpAndSettle();
    expect(find.textContaining('protected data is unreadable'), findsOneWidget);
    await tester.tap(find.text('Import database'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('Export database'));
    await tester.pumpAndSettle();
    expect(imports, 1);
    expect(exports, 1);
  }, variant: platforms);

  testWidgets('chat cache clear uses the exception screen and confirms once',
      (tester) async {
    var clears = 0;
    await tester.pumpWidget(StartupFailureApp(
      failure: StartupFailure.capture(
          StartupPhase.legacyDatabase, const FormatException()),
      onClearDownloadedCache: () async => clears++,
      reopenGuidance: 'Close and reopen.',
      loadBuildLabel: () async => '0.0.0+1',
    ));
    await tester.pumpAndSettle();
    await tester.tap(find.text('Details and logs'));
    await tester.pumpAndSettle();
    final action = find.widgetWithText(OutlinedButton, 'Clear downloaded chats');
    await tester.ensureVisible(action);
    await tester.tap(action);
    await tester.pumpAndSettle();
    await tester.tap(find.text('Cancel'));
    await tester.pumpAndSettle();
    expect(clears, 0);
    await tester.tap(action);
    await tester.pumpAndSettle();
    await tester
        .tap(find.widgetWithText(FilledButton, 'Clear downloaded chats'));
    await tester.pumpAndSettle();
    expect(clears, 1);
    expect(find.textContaining('Reopen WebexLite'), findsOneWidget);
  }, variant: platforms);

  testWidgets('retry is explicit and failure is sanitized', (tester) async {
    var retries = 0;
    await mount(tester, retry: true, onRetry: () async {
      retries++;
      throw StateError('private-action-value');
    });
    await tester.tap(find.text('Retry'));
    await tester.pumpAndSettle();
    expect(retries, 1);
    expect(find.textContaining('private-action-value'), findsNothing);
    expect(find.textContaining('Could not complete'), findsOneWidget);
  }, variant: platforms);

  testWidgets('narrow phone screen remains scrollable without overflow',
      (tester) async {
    tester.view.physicalSize = const Size(320, 650);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);
    await mount(tester, onExit: () async {}, onReset: () async {});
    await tester.ensureVisible(find.text('Details and logs'));
    await tester.tap(find.text('Details and logs'));
    await tester.pumpAndSettle();
    expect(tester.takeException(), isNull);
    expect(find.byType(SingleChildScrollView), findsWidgets);
  }, variant: platforms);
}
