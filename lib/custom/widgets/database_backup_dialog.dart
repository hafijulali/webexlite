import 'dart:io' show Platform;
import 'dart:typed_data';

import 'package:file_picker/file_picker.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import '../../core/services/database_backup_app.dart';
import '../../core/services/database_backup_export.dart';
import '../../init.dart' as app;

enum DatabaseBackupAction { export, import, exportJson, chooseExport }

Future<bool> confirmBackupReplacement(
  BuildContext context, {
  required String description,
  String? preview,
}) async =>
    await showDialog<bool>(
      context: context,
      builder: (context) => AlertDialog(
        scrollable: true,
        title: const Text('Replace local data?'),
        content:
            Text(preview == null ? description : '$preview\n\n$description'),
        actions: [
          TextButton(
              onPressed: () => Navigator.pop(context, false),
              child: const Text('Cancel')),
          FilledButton(
              onPressed: () => Navigator.pop(context, true),
              child: const Text('Apply backup')),
        ],
      ),
    ) ??
    false;

Future<void> showDatabaseBackupDialog(BuildContext context,
        {DatabaseBackupOperations? operations,
        FilePicker? picker,
        DatabaseBackupAction? initialAction}) =>
    showDialog<void>(
        context: context,
        barrierDismissible: false,
        builder: (_) => DatabaseBackupDialog(
            operations: operations ?? AppDatabaseBackup(),
            picker: picker,
            initialAction: initialAction));

class DatabaseBackupDialog extends StatefulWidget {
  const DatabaseBackupDialog(
      {super.key, required this.operations, this.picker, this.initialAction});
  final DatabaseBackupOperations operations;
  final FilePicker? picker;
  final DatabaseBackupAction? initialAction;

  @override
  State<DatabaseBackupDialog> createState() => _DatabaseBackupDialogState();
}

class _DatabaseBackupDialogState extends State<DatabaseBackupDialog> {
  static const _maxBytes = 64 * 1024 * 1024;
  static const _importUnavailable =
      'Import is temporarily unavailable. Try again when the database is ready.';
  bool _busy = false;
  bool _confirming = false;
  String? _message;
  FilePicker get _picker => widget.picker ?? FilePicker.platform;
  bool get _jsonExport =>
      widget.initialAction == DatabaseBackupAction.exportJson;

  @override
  void initState() {
    super.initState();
    if (widget.initialAction != null &&
        widget.initialAction != DatabaseBackupAction.chooseExport) {
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (mounted) _run(widget.initialAction!);
      });
    }
  }

  Future<void> _run(DatabaseBackupAction action) async {
    if (_busy) return;
    final exporting = action != DatabaseBackupAction.import;
    if (exporting && app.databaseRestoreNeedsRecovery) {
      setState(() => _message = 'Import a complete backup to recover the app.');
      return;
    }
    if (action == DatabaseBackupAction.import && !widget.operations.canImport) {
      setState(() => _message = _importUnavailable);
      return;
    }
    setState(() {
      _busy = true;
      _message = null;
    });
    var restoring = false;
    try {
      if (!exporting && !kIsWeb && Platform.isAndroid) {
        // Android import needs the isolated staged profile and its original
        // rollback, even when normal startup succeeded.
        await const MethodChannel('webexlite/startup')
            .invokeMethod<void>('enterDataRecovery', 'import');
        return;
      }
      if (exporting) {
        final backup = await widget.operations.exportBackup();
        if (!mounted) return;
        final bytes = action == DatabaseBackupAction.exportJson
            ? const DatabaseBackupExporter().encodeJsonFilesFromBackup(backup)
            : backup;
        final stamp =
            DateTime.now().toUtc().toIso8601String().replaceAll(':', '-');
        final path = await _picker.saveFile(
            dialogTitle: action == DatabaseBackupAction.exportJson
                ? 'Save WebexLite JSON export'
                : 'Save WebexLite backup',
            fileName:
                'webexlite-${action == DatabaseBackupAction.exportJson ? 'json' : 'backup'}-$stamp.zip',
            type: FileType.custom,
            allowedExtensions: ['zip'],
            bytes: bytes);
        if (mounted) {
          setState(() => _message = kIsWeb
              ? 'ZIP download started.'
              : path == null
                  ? 'Export canceled.'
                  : 'ZIP saved.');
        }
      } else {
        final result = await _picker.pickFiles(
            dialogTitle: 'Choose a WebexLite backup',
            type: FileType.custom,
            allowedExtensions: ['zip'],
            withReadStream: true);
        if (!mounted || result == null) return;
        final file = result.files.single;
        if (file.size > _maxBytes) {
          throw const FormatException('Backup too large.');
        }
        Uint8List bytes;
        if (file.bytes != null) {
          bytes = file.bytes!;
          if (bytes.length > _maxBytes) {
            throw const FormatException('Backup too large.');
          }
        } else {
          final stream = file.readStream;
          if (stream == null) {
            throw const FormatException('Backup is unreadable.');
          }
          final data = BytesBuilder(copy: false);
          await for (final chunk in stream) {
            if (data.length + chunk.length > _maxBytes) {
              throw const FormatException('Backup too large.');
            }
            data.add(chunk);
          }
          bytes = data.takeBytes();
        }
        final snapshot = widget.operations.inspectBackup(bytes);
        if (!mounted || !widget.operations.canImport) return;
        setState(() => _confirming = true);
        final confirmed = await confirmBackupReplacement(context,
            description:
                'This backup replaces local data, including account settings and drafts.');
        if (!confirmed || !mounted || !widget.operations.canImport) return;
        setState(() => _confirming = false);
        restoring = true;
        await widget.operations.restoreBackup(snapshot);
        if (mounted) setState(() => _message = 'Database restored.');
      }
    } on FormatException {
      if (mounted) {
        setState(() => _message = exporting
            ? 'Could not export the database. Try again.'
            : restoring
                ? 'Restore could not finish. Keep your backup and restart the app before trying again.'
                : 'Could not read this backup. Choose a valid WebexLite ZIP.');
      }
    } catch (_) {
      if (mounted) {
        setState(() => _message = exporting
            ? 'Could not export the database. Try again.'
            : restoring
                ? 'Restore could not finish. Keep your backup and restart the app before trying again.'
                : 'Could not read the selected file. Try selecting it again.');
      }
    } finally {
      if (mounted)
        setState(() {
          _busy = false;
          _confirming = false;
        });
    }
  }

  bool get _canShowImport =>
      widget.initialAction == null ||
      widget.initialAction == DatabaseBackupAction.import;
  bool get _canShowExport =>
      widget.initialAction != DatabaseBackupAction.import &&
      !app.databaseRestoreNeedsRecovery;

  @override
  Widget build(BuildContext context) => PopScope(
      canPop: !_busy,
      child: AlertDialog(
          title: Text(switch (widget.initialAction) {
            DatabaseBackupAction.import => 'Import database',
            null => 'Database backup',
            _ => 'Export database',
          }),
          content: SizedBox(
              width: 400,
              child: SingleChildScrollView(
                  child: Column(mainAxisSize: MainAxisSize.min, children: [
                if (_canShowExport && !_jsonExport) ...[
                  FilledButton.icon(
                      onPressed: _busy
                          ? null
                          : () => _run(DatabaseBackupAction.export),
                      icon: const Icon(Icons.upload_file_outlined),
                      label: const Text('Export ZIP')),
                  const SizedBox(height: 12),
                ],
                if (_canShowExport &&
                    (_jsonExport ||
                        widget.initialAction ==
                            DatabaseBackupAction.chooseExport))
                  OutlinedButton.icon(
                    onPressed: _busy
                        ? null
                        : () => _run(DatabaseBackupAction.exportJson),
                    icon: const Icon(Icons.data_object),
                    label: const Text('Export JSON ZIP'),
                  ),
                if (_canShowImport)
                  OutlinedButton.icon(
                      onPressed: _busy || !widget.operations.canImport
                          ? null
                          : () => _run(DatabaseBackupAction.import),
                      icon: const Icon(Icons.file_download_outlined),
                      label: const Text('Import ZIP')),
                if (_canShowImport &&
                    !widget.operations.canImport &&
                    _message != _importUnavailable)
                  const Padding(
                      padding: EdgeInsets.only(top: 12),
                      child: Text(_importUnavailable)),
                if (_busy && !_confirming)
                  const Padding(
                      padding: EdgeInsets.only(top: 16),
                      child: LinearProgressIndicator()),
                if (_message != null)
                  Padding(
                      padding: const EdgeInsets.only(top: 16),
                      child: Text(_message!)),
              ]))),
          actions: [
            TextButton(
                onPressed: _busy ? null : () => Navigator.pop(context),
                child: const Text('Close')),
          ]));
}
