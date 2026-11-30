import 'dart:async';
import 'dart:typed_data';

import 'package:file_picker/file_picker.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:hive_ce/hive.dart';
import 'package:webexlite/core/services/database_backup_app.dart';
import 'package:webexlite/custom/widgets/database_backup_dialog.dart';
import 'package:webexlite/init.dart' as app;
import 'package:webexlite/screens/settings_page/import_database/import_database.dart';

class _Operations implements DatabaseBackupOperations {
  @override
  bool canImport = true;
  int exports = 0;
  int imports = 0;
  int inspections = 0;
  bool invalid = false;
  Completer<Uint8List>? pendingExport;
  final snapshot = <String, Map<dynamic, dynamic>>{
    'settings': {'theme': 'dark'},
    'messages': {1: 'hello'},
  };
  @override
  Future<Uint8List> exportBackup() async {
    exports++;
    if (pendingExport != null) return pendingExport!.future;
    return Uint8List.fromList([1, 2, 3]);
  }

  @override
  Map<String, Map<dynamic, dynamic>> inspectBackup(Uint8List bytes) {
    inspections++;
    if (invalid) throw const FormatException('private content must not show');
    return snapshot;
  }

  @override
  Future<void> restoreBackup(Map<String, Map<dynamic, dynamic>> data) async {
    imports++;
  }
}

class _Picker extends FilePicker {
  bool cancel = false;
  int saves = 0;
  int picks = 0;
  int size = 3;
  Uint8List? saved;
  @override
  Future<String?> saveFile({
    String? dialogTitle,
    String? fileName,
    String? initialDirectory,
    FileType type = FileType.any,
    List<String>? allowedExtensions,
    Uint8List? bytes,
    bool lockParentWindow = false,
  }) async {
    saves++;
    saved = bytes;
    return cancel ? null : '/selected/backup.zip';
  }

  @override
  Future<FilePickerResult?> pickFiles({
    String? dialogTitle,
    String? initialDirectory,
    FileType type = FileType.any,
    List<String>? allowedExtensions,
    Function(FilePickerStatus)? onFileLoading,
    bool allowCompression = true,
    int compressionQuality = 30,
    bool allowMultiple = false,
    bool withData = false,
    bool withReadStream = false,
    bool lockParentWindow = false,
    bool readSequential = false,
  }) async {
    picks++;
    return cancel
        ? null
        : FilePickerResult([
            PlatformFile(
                name: 'backup.zip',
                size: size,
                bytes: Uint8List.fromList([1, 2, 3])),
          ]);
  }
}

class _RecoveryControl extends Fake implements Box<dynamic> {
  @override
  dynamic get(dynamic key, {dynamic defaultValue}) =>
      key == 'pending' ? true : defaultValue;
}

void main() {
  late _Operations operations;
  late _Picker picker;
  setUp(() {
    operations = _Operations();
    picker = _Picker();
  });
  tearDown(() {
    app.restoreControlDatabase = null;
  });

  Future<void> open(WidgetTester tester,
          {DatabaseBackupAction? initialAction}) =>
      tester.pumpWidget(MaterialApp(
          home: Scaffold(
              body: DatabaseBackupDialog(
                  operations: operations,
                  picker: picker,
                  initialAction: initialAction))));

  void expectNoExportWarnings() {
    expect(find.text('Export account data?'), findsNothing);
    expect(find.textContaining('credentials'), findsNothing);
    expect(find.textContaining('not encrypted'), findsNothing);
    expect(find.textContaining('Keep it private'), findsNothing);
  }

  for (final action in [
    DatabaseBackupAction.import,
    DatabaseBackupAction.export
  ]) {
    testWidgets(
        'recovery dialog hides export even after picker cancellation: $action',
        (tester) async {
      app.restoreControlDatabase = _RecoveryControl();
      picker.cancel = true;
      await open(tester, initialAction: action);
      await tester.pumpAndSettle();
      expect(find.text('Export ZIP'), findsNothing);
      expect(find.text('Import ZIP'), findsOneWidget);
      expect(operations.exports, 0);
      expect(picker.saves, 0);
      expect(find.textContaining('credentials'), findsNothing);
    });
  }

  testWidgets('export goes straight to the save picker without warnings',
      (tester) async {
    await open(tester);
    expectNoExportWarnings();
    await tester.tap(find.text('Export ZIP'));
    await tester.pumpAndSettle();
    expectNoExportWarnings();
    expect(find.text('Cancel'), findsNothing);
    expect(operations.exports, 1);
    expect(picker.saves, 1);
    expect(picker.saved, [1, 2, 3]);
    expect(find.text('ZIP saved.'), findsOneWidget);
  });

  testWidgets('Settings export initial action saves without a second action',
      (tester) async {
    await open(tester, initialAction: DatabaseBackupAction.export);
    await tester.pumpAndSettle();
    expect(operations.exports, 1);
    expect(picker.saves, 1);
    expectNoExportWarnings();
    expect(find.text('ZIP saved.'), findsOneWidget);
  });

  testWidgets('canceling export does not claim the ZIP was saved',
      (tester) async {
    picker.cancel = true;
    await open(tester, initialAction: DatabaseBackupAction.export);
    await tester.pumpAndSettle();
    expect(picker.saves, 1);
    expect(find.text('Export canceled.'), findsOneWidget);
    expect(find.text('ZIP saved.'), findsNothing);
  });

  testWidgets('Settings import initial action works with a signed-in account',
      (tester) async {
    final previousAccessToken = app.accessToken;
    app.accessToken = 'synthetic-ui-test-account';
    addTearDown(() => app.accessToken = previousAccessToken);
    await open(tester, initialAction: DatabaseBackupAction.import);
    await tester.pumpAndSettle();
    expect(picker.picks, 1);
    expect(find.text('Replace local database?'), findsOneWidget);
    expect(
        find.text(
            '2 databases · 2 records.\n\nReplace current local data with this backup?'),
        findsOneWidget);
    expect(find.textContaining('sign-in screen'), findsNothing);
    expect(find.textContaining('trust'), findsNothing);
    expect(operations.imports, 0);
    await tester.tap(find.text('Replace data'));
    await tester.pumpAndSettle();
    expect(operations.imports, 1);
    expect(app.accessToken, 'synthetic-ui-test-account');
    expect(find.text('Database restored.'), findsOneWidget);
  });

  testWidgets('Settings import tile does not redirect users to sign-in',
      (tester) async {
    await tester.pumpWidget(MaterialApp(
        home: Scaffold(
            body: Builder(
      builder: (context) => importDatabase(context),
    ))));
    final tile = tester.widget<ListTile>(find.byType(ListTile));
    expect(tile.onTap, isNotNull);
    expect(tile.subtitle, isNull);
    expect(find.textContaining('sign-in screen'), findsNothing);
  });

  testWidgets('import previews records and requires replacement confirmation',
      (tester) async {
    await open(tester);
    await tester.tap(find.text('Import ZIP'));
    await tester.pumpAndSettle();
    expect(find.text('Replace local database?'), findsOneWidget);
    expect(find.textContaining('2 databases'), findsOneWidget);
    expect(find.textContaining('2 records'), findsOneWidget);
    expect(operations.imports, 0);
    await tester.tap(find.text('Cancel'));
    await tester.pumpAndSettle();
    expect(operations.imports, 0);
    await tester.tap(find.text('Import ZIP'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('Replace data'));
    await tester.pumpAndSettle();
    expect(operations.imports, 1);
    expect(find.text('Database restored.'), findsOneWidget);
  });

  testWidgets('picker cancellation does not import or claim success',
      (tester) async {
    picker.cancel = true;
    await open(tester);
    await tester.tap(find.text('Import ZIP'));
    await tester.pumpAndSettle();
    expect(operations.imports, 0);
    expect(find.text('Replace local database?'), findsNothing);
    expect(find.text('Database restored.'), findsNothing);
  });

  testWidgets(
      'unavailable import uses neutral copy and leaves export available',
      (tester) async {
    operations.canImport = false;
    await open(tester);
    final button = tester.widget<OutlinedButton>(
        find.widgetWithText(OutlinedButton, 'Import ZIP'));
    expect(button.onPressed, isNull);
    expect(
        find.text(
            'Import is temporarily unavailable. Try again when the database is ready.'),
        findsOneWidget);
    expect(find.textContaining('sign-in screen'), findsNothing);
    await tester.tap(find.text('Export ZIP'));
    await tester.pumpAndSettle();
    expect(picker.saves, 1);
    expectNoExportWarnings();
  });

  testWidgets('unavailable Settings import does not open a picker',
      (tester) async {
    operations.canImport = false;
    await open(tester, initialAction: DatabaseBackupAction.import);
    await tester.pumpAndSettle();
    expect(picker.picks, 0);
    expect(operations.imports, 0);
    expect(find.textContaining('sign-in screen'), findsNothing);
    expect(
        find.text(
            'Import is temporarily unavailable. Try again when the database is ready.'),
        findsWidgets);
  });

  testWidgets('busy export disables controls and prevents duplicate work',
      (tester) async {
    final pending = operations.pendingExport = Completer<Uint8List>();
    await open(tester);
    final start = tester
        .widget<FilledButton>(find.widgetWithText(FilledButton, 'Export ZIP'))
        .onPressed!;
    start();
    start();
    await tester.pump();
    expect(operations.exports, 1);
    expect(picker.saves, 0);
    expect(
        tester
            .widget<FilledButton>(
                find.widgetWithText(FilledButton, 'Export ZIP'))
            .onPressed,
        isNull);
    expect(
        tester
            .widget<OutlinedButton>(
                find.widgetWithText(OutlinedButton, 'Import ZIP'))
            .onPressed,
        isNull);
    expect(
        tester
            .widget<TextButton>(find.widgetWithText(TextButton, 'Close'))
            .onPressed,
        isNull);
    pending.complete(Uint8List.fromList([1, 2, 3]));
    await tester.pumpAndSettle();
    expect(picker.saves, 1);
  });

  testWidgets('availability is rechecked after replacement confirmation',
      (tester) async {
    await open(tester, initialAction: DatabaseBackupAction.import);
    await tester.pumpAndSettle();
    operations.canImport = false;
    await tester.tap(find.text('Replace data'));
    await tester.pumpAndSettle();
    expect(operations.imports, 0);
  });

  testWidgets('oversized ZIP is rejected before inspection or replacement',
      (tester) async {
    picker.size = 64 * 1024 * 1024 + 1;
    await open(tester, initialAction: DatabaseBackupAction.import);
    await tester.pumpAndSettle();
    expect(operations.inspections, 0);
    expect(operations.imports, 0);
    expect(find.text('Replace local database?'), findsNothing);
    expect(find.textContaining('Choose a valid WebexLite ZIP'), findsOneWidget);
  });

  testWidgets('invalid ZIP leaves storage untouched and hides raw error',
      (tester) async {
    operations.invalid = true;
    await open(tester);
    await tester.tap(find.text('Import ZIP'));
    await tester.pumpAndSettle();
    expect(operations.imports, 0);
    expect(find.textContaining('private content'), findsNothing);
    expect(find.textContaining('Choose a valid WebexLite ZIP'), findsOneWidget);
  });

  testWidgets('backup controls fit a narrow screen with large text',
      (tester) async {
    tester.view.physicalSize = const Size(320, 568);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);
    await tester.pumpWidget(MaterialApp(
        builder: (context, child) => MediaQuery(
            data: MediaQuery.of(context)
                .copyWith(textScaler: const TextScaler.linear(1.7)),
            child: child!),
        home: Scaffold(
            body:
                DatabaseBackupDialog(operations: operations, picker: picker))));
    expect(tester.takeException(), isNull);
    await tester.ensureVisible(find.text('Import ZIP'));
    await tester.tap(find.text('Import ZIP'));
    await tester.pumpAndSettle();
    expect(tester.takeException(), isNull);
    expect(find.text('Replace local database?'), findsOneWidget);
    await tester.tap(find.text('Cancel'));
    await tester.pumpAndSettle();
  });
}
