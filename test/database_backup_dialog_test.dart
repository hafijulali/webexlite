import 'dart:typed_data';

import 'package:file_picker/file_picker.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:webexlite/core/services/database_backup_app.dart';
import 'package:webexlite/custom/widgets/database_backup_dialog.dart';

class _Operations implements DatabaseBackupOperations {
  @override
  bool canImport = true;
  int exports = 0;
  int imports = 0;
  bool invalid = false;
  final snapshot = <String, Map<dynamic, dynamic>>{
    'settings': {'theme': 'dark'},
    'messages': {1: 'hello'},
  };
  @override
  Future<Uint8List> exportBackup() async {
    exports++;
    return Uint8List.fromList([1, 2, 3]);
  }

  @override
  Map<String, Map<dynamic, dynamic>> inspectBackup(Uint8List bytes) {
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
  }) async =>
      cancel
          ? null
          : FilePickerResult([
              PlatformFile(
                  name: 'backup.zip',
                  size: 3,
                  bytes: Uint8List.fromList([1, 2, 3])),
            ]);
}

void main() {
  late _Operations operations;
  late _Picker picker;
  setUp(() {
    operations = _Operations();
    picker = _Picker();
  });

  Future<void> open(WidgetTester tester) => tester.pumpWidget(MaterialApp(
      home: Scaffold(
          body: DatabaseBackupDialog(operations: operations, picker: picker))));

  testWidgets('export warns before creating or saving credential ZIP',
      (tester) async {
    await open(tester);
    await tester.tap(find.text('Export ZIP'));
    await tester.pumpAndSettle();
    expect(find.text('Export account data?'), findsOneWidget);
    expect(operations.exports, 0);
    expect(picker.saves, 0);
    await tester.tap(find.text('Cancel'));
    await tester.pumpAndSettle();
    expect(operations.exports, 0);
    await tester.tap(find.text('Export ZIP'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('Export ZIP').last);
    await tester.pumpAndSettle();
    expect(operations.exports, 1);
    expect(picker.saved, [1, 2, 3]);
    expect(find.text('ZIP saved.'), findsOneWidget);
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

  testWidgets('signed-in import is disabled; export remains available',
      (tester) async {
    operations.canImport = false;
    await open(tester);
    final button = tester.widget<OutlinedButton>(
        find.widgetWithText(OutlinedButton, 'Import ZIP'));
    expect(button.onPressed, isNull);
    await tester.tap(find.text('Export ZIP'));
    await tester.pumpAndSettle();
    expect(find.text('Export account data?'), findsOneWidget);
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
    await tester.ensureVisible(find.text('Export ZIP'));
    await tester.tap(find.text('Export ZIP'));
    await tester.pumpAndSettle();
    expect(tester.takeException(), isNull);
    expect(find.text('Export account data?'), findsOneWidget);
    await tester.tap(find.text('Cancel'));
    await tester.pumpAndSettle();
  });
}
