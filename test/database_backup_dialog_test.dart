import 'dart:async';
import 'dart:convert';
import 'dart:typed_data';

import 'package:file_picker/file_picker.dart';
import 'package:archive/archive.dart';
import 'package:flutter/foundation.dart' show defaultTargetPlatform, kIsWeb;
import 'package:webexlite/core/theme/material_compat.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:hive_ce/hive.dart';
import 'package:webexlite/core/services/database_backup_app.dart';
import 'package:webexlite/core/services/database_backup_export.dart';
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
  bool failRestoreFormat = false;
  Object? exportError;
  Uint8List? exportBytes;
  bool disableAfterInspection = false;
  Uint8List? inspectedBytes;
  Completer<void>? pendingRestore;
  Completer<Uint8List>? pendingExport;
  final snapshot = <String, Map<dynamic, dynamic>>{
    'settings': {'theme': 'dark'},
    'messages': {1: 'hello'},
  };
  @override
  Future<Uint8List> exportBackup() async {
    exports++;
    if (exportError != null) throw exportError!;
    if (pendingExport != null) return pendingExport!.future;
    return exportBytes ?? Uint8List.fromList([1, 2, 3]);
  }

  @override
  Map<String, Map<dynamic, dynamic>> inspectBackup(Uint8List bytes) {
    inspections++;
    inspectedBytes = Uint8List.fromList(bytes);
    if (disableAfterInspection) canImport = false;
    if (invalid) throw const FormatException('private content must not show');
    return snapshot;
  }

  @override
  Future<void> restoreBackup(Map<String, Map<dynamic, dynamic>> data) async {
    imports++;
    await pendingRestore?.future;
    if (failRestoreFormat) {
      throw const FormatException('private restore detail must not show');
    }
  }
}

class _Picker extends FilePicker {
  bool cancel = false;
  bool streamOnly = false;
  StreamController<List<int>>? selectedStream;
  bool requestedReadStream = false;
  int saves = 0;
  int picks = 0;
  int size = 3;
  Uint8List? saved;
  String? savedName;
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
    savedName = fileName;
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
    requestedReadStream = withReadStream;
    if (streamOnly && !cancel) {
      selectedStream = StreamController<List<int>>(sync: true);
    }
    return cancel
        ? null
        : FilePickerResult([
            PlatformFile(
                name: 'backup.zip',
                size: size,
                bytes: streamOnly ? null : Uint8List.fromList([1, 2, 3]),
                readStream: selectedStream?.stream),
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

  void expectExportOutcome({bool pickerReturnedNull = false}) {
    final expected = kIsWeb
        ? 'ZIP download started.'
        : pickerReturnedNull
            ? 'Export canceled.'
            : 'ZIP saved.';
    for (final message in [
      'ZIP download started.',
      'Export canceled.',
      'ZIP saved.',
    ]) {
      expect(find.text(message),
          message == expected ? findsOneWidget : findsNothing);
    }
  }

  testWidgets('JSON export saves every database as JSON in one ZIP',
      (tester) async {
    operations.exportBytes = const DatabaseBackupExporter().encode({
      'settings': {'theme': 'dark'},
      'messages': {1: 'hello'},
      'empty': {},
    });
    await open(tester, initialAction: DatabaseBackupAction.exportJson);
    await tester.pumpAndSettle();
    expect(operations.exports, 1);
    expect(operations.imports, 0);
    expect(picker.saves, 1);
    final platform = kIsWeb ? 'web' : defaultTargetPlatform.name.toLowerCase();
    expect(picker.savedName, startsWith('webexlite-json-$platform-'));
    expect(picker.savedName, endsWith('.zip'));
    final files = ZipDecoder().decodeBytes(picker.saved!, verify: true).files;
    expect(files.map((file) => file.name).toSet(), {
      'manifest.json',
      'databases/settings.json',
      'databases/messages.json',
      'databases/empty.json',
    });
    for (final file in files) {
      expect(jsonDecode(utf8.decode(file.content)), isA<Map>());
    }
    expect(find.text('Import ZIP'), findsNothing);
    expectExportOutcome();
  });

  testWidgets('null JSON picker result never claims a saved archive on web',
      (tester) async {
    operations.exportBytes =
        const DatabaseBackupExporter().encode({'empty': {}});
    picker.cancel = true;
    await open(tester, initialAction: DatabaseBackupAction.exportJson);
    await tester.pumpAndSettle();
    expectExportOutcome(pickerReturnedNull: true);
    expect(operations.imports, 0);
  });

  testWidgets('JSON export failure is sanitized and never invokes import',
      (tester) async {
    operations.exportError = const FormatException('private account content');
    await open(tester, initialAction: DatabaseBackupAction.exportJson);
    await tester.pumpAndSettle();
    expect(picker.saves, 0);
    expect(operations.imports, 0);
    expect(
        find.text('Could not export the database. Try again.'), findsOneWidget);
    expect(find.textContaining('private account content'), findsNothing);
  });

  testWidgets('JSON export is blocked during interrupted restore recovery',
      (tester) async {
    app.restoreControlDatabase = _RecoveryControl();
    await open(tester, initialAction: DatabaseBackupAction.exportJson);
    await tester.pumpAndSettle();
    expect(operations.exports, 0);
    expect(picker.saves, 0);
    expect(find.text('Export JSON ZIP'), findsNothing);
  });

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
      expect(
          find.text('Import ZIP'),
          action == DatabaseBackupAction.import
              ? findsOneWidget
              : findsNothing);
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
    final platform = kIsWeb ? 'web' : defaultTargetPlatform.name.toLowerCase();
    expect(picker.savedName, startsWith('webexlite-backup-$platform-'));
    expect(picker.savedName, endsWith('.zip'));
    expect(picker.saved, [1, 2, 3]);
    expectExportOutcome();
  });

  testWidgets(
      'Settings export requests save or download without a second action',
      (tester) async {
    await open(tester, initialAction: DatabaseBackupAction.export);
    await tester.pumpAndSettle();
    expect(operations.exports, 1);
    expect(picker.saves, 1);
    expectNoExportWarnings();
    expectExportOutcome();
  });

  testWidgets('null export picker result never claims a saved archive on web',
      (tester) async {
    picker.cancel = true;
    await open(tester, initialAction: DatabaseBackupAction.export);
    await tester.pumpAndSettle();
    expect(picker.saves, 1);
    expectExportOutcome(pickerReturnedNull: true);
  });

  testWidgets('Settings import initial action works with a signed-in account',
      (tester) async {
    final previousAccessToken = app.accessToken;
    app.accessToken = 'synthetic-ui-test-account';
    addTearDown(() => app.accessToken = previousAccessToken);
    await open(tester, initialAction: DatabaseBackupAction.import);
    await tester.pumpAndSettle();
    expect(picker.picks, 1);
    expect(find.text('Export ZIP'), findsNothing);
    expect(find.text('Replace data'), findsNothing);
    expect(find.textContaining('sign-in screen'), findsNothing);
    expect(find.textContaining('trust'), findsNothing);
    expect(operations.imports, 0);
    expect(find.text('Replace local data?'), findsOneWidget);
    await tester.tap(find.text('Apply backup'));
    await tester.pump();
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

  testWidgets('valid ZIP only imports after one replacement confirmation',
      (tester) async {
    await open(tester);
    await tester.tap(find.text('Import ZIP'));
    await tester.pumpAndSettle();
    expect(picker.picks, 1);
    expect(operations.inspections, 1);
    expect(operations.imports, 0);
    expect(find.text('Replace local data?'), findsOneWidget);
    await tester.tap(find.text('Apply backup'));
    await tester.pump();
    await tester.pumpAndSettle();
    expect(operations.imports, 1);
    expect(find.text('Replace local data?'), findsNothing);
    expect(find.text('Replace data'), findsNothing);
    expect(find.text('Database restored.'), findsOneWidget);
  });

  testWidgets('stream-only picker imports validated bytes after stream closes',
      (tester) async {
    picker.streamOnly = true;
    await open(tester, initialAction: DatabaseBackupAction.import);
    await tester.pump();
    final stream = picker.selectedStream!;
    expect(stream.hasListener, isTrue);
    expect(operations.inspections, 0);
    expect(operations.imports, 0);
    // Deliver external file-read events outside the widget fake clock. Await
    // actual stream consumption instead of spinning the busy indicator.
    await tester.runAsync(() async {
      stream.add([1]);
      stream.add([2, 3]);
      await stream.close();
    });
    await tester.pumpAndSettle();
    expect(picker.requestedReadStream, isTrue);
    expect(operations.inspectedBytes, [1, 2, 3]);
    expect(operations.inspections, 1);
    expect(operations.imports, 0);
    expect(find.text('Replace local data?'), findsOneWidget);
    await tester.tap(find.text('Apply backup'));
    await tester.pump();
    await tester.pumpAndSettle();
    expect(operations.imports, 1);
    expect(find.text('Replace data'), findsNothing);
    expect(find.text('Database restored.'), findsOneWidget);
  });

  testWidgets('canceling the replacement never writes local data',
      (tester) async {
    await open(tester, initialAction: DatabaseBackupAction.import);
    await tester.pumpAndSettle();
    expect(picker.picks, 1);
    expect(find.text('Replace local data?'), findsOneWidget);
    await tester.tap(find.text('Cancel'));
    await tester.pumpAndSettle();
    expect(operations.imports, 0);
    expect(find.text('Replace local data?'), findsNothing);
    expect(find.text('Export ZIP'), findsNothing);
  });

  testWidgets('export choice mode contains only export actions',
      (tester) async {
    await open(tester, initialAction: DatabaseBackupAction.chooseExport);
    await tester.pumpAndSettle();
    expect(picker.saves, 0);
    expect(find.text('Import ZIP'), findsNothing);
    expect(find.text('Export JSON ZIP'), findsOneWidget);
    await tester.tap(find.text('Export ZIP'));
    await tester.pumpAndSettle();
    expect(picker.saves, 1);
    expect(operations.imports, 0);
  });

  testWidgets('picker cancellation does not import or claim success',
      (tester) async {
    picker.cancel = true;
    await open(tester);
    await tester.tap(find.text('Import ZIP'));
    await tester.pumpAndSettle();
    expect(operations.imports, 0);
    expect(find.text('Replace local data?'), findsNothing);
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

  testWidgets('availability is rechecked after backup inspection',
      (tester) async {
    operations.disableAfterInspection = true;
    await open(tester, initialAction: DatabaseBackupAction.import);
    await tester.pumpAndSettle();
    expect(operations.inspections, 1);
    expect(operations.imports, 0);
    expect(find.text('Replace local data?'), findsNothing);
    expect(find.text('Database restored.'), findsNothing);
  });

  testWidgets('busy restore disables controls and prevents duplicate imports',
      (tester) async {
    final pending = operations.pendingRestore = Completer<void>();
    await open(tester);
    final start = tester
        .widget<OutlinedButton>(
            find.widgetWithText(OutlinedButton, 'Import ZIP'))
        .onPressed!;
    start();
    start();
    await tester.pumpAndSettle();
    expect(picker.picks, 1);
    expect(operations.imports, 0);
    expect(find.text('Replace local data?'), findsOneWidget);
    await tester.tap(find.text('Apply backup'));
    await tester.pump();
    expect(operations.imports, 1);
    expect(
        tester
            .widget<OutlinedButton>(
                find.widgetWithText(OutlinedButton, 'Import ZIP'))
            .onPressed,
        isNull);
    expect(
        tester
            .widget<FilledButton>(
                find.widgetWithText(FilledButton, 'Export ZIP'))
            .onPressed,
        isNull);
    expect(
        tester
            .widget<TextButton>(find.widgetWithText(TextButton, 'Close'))
            .onPressed,
        isNull);
    expect(find.text('Replace data'), findsNothing);
    pending.complete();
    await tester.pumpAndSettle();
    expect(operations.imports, 1);
    expect(find.text('Database restored.'), findsOneWidget);
  });

  testWidgets('oversized ZIP is rejected before inspection or replacement',
      (tester) async {
    picker.size = 64 * 1024 * 1024 + 1;
    await open(tester, initialAction: DatabaseBackupAction.import);
    await tester.pumpAndSettle();
    expect(operations.inspections, 0);
    expect(operations.imports, 0);
    expect(find.text('Replace local data?'), findsNothing);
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

  testWidgets('export format failure retains export-specific error copy',
      (tester) async {
    operations.exportError = const FormatException('private export detail');
    await open(tester, initialAction: DatabaseBackupAction.export);
    await tester.pumpAndSettle();
    expect(operations.exports, 1);
    expect(picker.saves, 0);
    expect(
        find.text('Could not export the database. Try again.'), findsOneWidget);
    expect(find.textContaining('Choose a valid WebexLite ZIP'), findsNothing);
    expect(find.textContaining('private export detail'), findsNothing);
    expect(find.text('ZIP saved.'), findsNothing);
  });

  testWidgets('stream read failure is reported before backup inspection',
      (tester) async {
    picker.streamOnly = true;
    await open(tester, initialAction: DatabaseBackupAction.import);
    await tester.pump();
    final stream = picker.selectedStream!;
    expect(stream.hasListener, isTrue);
    await tester.runAsync(() async {
      stream.add([1]);
      stream.addError(StateError('private read detail'));
      await stream.close();
    });
    await tester.pumpAndSettle();
    expect(operations.inspections, 0);
    expect(operations.imports, 0);
    expect(
        find.text('Could not read the selected file. Try selecting it again.'),
        findsOneWidget);
    expect(find.textContaining('Choose a valid WebexLite ZIP'), findsNothing);
    expect(find.textContaining('private read detail'), findsNothing);
    expect(find.text('Database restored.'), findsNothing);
  });

  testWidgets('valid ZIP restore failure is not reported as an invalid file',
      (tester) async {
    operations.failRestoreFormat = true;
    await open(tester, initialAction: DatabaseBackupAction.import);
    await tester.pumpAndSettle();
    expect(operations.inspections, 1);
    expect(operations.imports, 0);
    expect(find.text('Replace local data?'), findsOneWidget);
    await tester.tap(find.text('Apply backup'));
    await tester.pump();
    await tester.pumpAndSettle();
    expect(operations.imports, 1);
    expect(find.textContaining('Restore could not finish'), findsOneWidget);
    expect(find.textContaining('Choose a valid WebexLite ZIP'), findsNothing);
    expect(find.textContaining('private restore detail'), findsNothing);
    expect(find.text('Database restored.'), findsNothing);
    expect(
        tester
            .widget<OutlinedButton>(
                find.widgetWithText(OutlinedButton, 'Import ZIP'))
            .onPressed,
        isNotNull);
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
    expect(operations.imports, 0);
    expect(find.text('Replace local data?'), findsOneWidget);
    await tester.tap(find.text('Apply backup'));
    await tester.pump();
    await tester.pumpAndSettle();
    expect(operations.imports, 1);
    expect(find.text('Database restored.'), findsOneWidget);
  });
}
