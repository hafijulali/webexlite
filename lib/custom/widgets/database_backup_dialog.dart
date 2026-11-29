import 'dart:typed_data';

import 'package:file_picker/file_picker.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';

import '../../core/services/database_backup_app.dart';

enum DatabaseBackupAction { export, import }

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
  bool _busy = false;
  bool _confirming = false;
  String? _message;
  FilePicker get _picker => widget.picker ?? FilePicker.platform;

  @override
  void initState() {
    super.initState();
    if (widget.initialAction != null) {
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (mounted) _run(widget.initialAction!);
      });
    }
  }

  Future<bool> _confirm(String title, String message, String action) async {
    setState(() => _confirming = true);
    try {
      return await showDialog<bool>(
              context: context,
              barrierDismissible: false,
              builder: (context) => AlertDialog(
                      scrollable: true,
                      title: Text(title),
                      content: Text(message),
                      actions: [
                        TextButton(
                            onPressed: () => Navigator.pop(context, false),
                            child: const Text('Cancel')),
                        FilledButton(
                            onPressed: () => Navigator.pop(context, true),
                            child: Text(action)),
                      ])) ??
          false;
    } finally {
      if (mounted) setState(() => _confirming = false);
    }
  }

  Future<void> _run(DatabaseBackupAction action) async {
    if (_busy) return;
    if (action == DatabaseBackupAction.import && !widget.operations.canImport) {
      setState(() => _message = 'Import is available on the sign-in screen.');
      return;
    }
    setState(() {
      _busy = true;
      _message = null;
    });
    try {
      if (action == DatabaseBackupAction.export) {
        if (!await _confirm(
            'Export account data?',
            'This ZIP is not encrypted. It includes saved account credentials, '
                'messages, cached data and settings. Anyone with this file may '
                'access the saved account. Keep it private.',
            'Export ZIP')) {
          return;
        }
        final bytes = await widget.operations.exportBackup();
        if (!mounted) return;
        final stamp =
            DateTime.now().toUtc().toIso8601String().replaceAll(':', '-');
        final path = await _picker.saveFile(
            dialogTitle: 'Save WebexLite backup',
            fileName: 'webexlite-backup-$stamp.zip',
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
        if (!mounted) return;
        final records =
            snapshot.values.fold<int>(0, (sum, box) => sum + box.length);
        if (!await _confirm(
            'Replace local database?',
            '${snapshot.length} databases · $records records.\n\n'
                'This replaces all current local data, including the saved '
                'account and settings. Only import a backup you trust.',
            'Replace data')) {
          return;
        }
        if (!mounted || !widget.operations.canImport) return;
        await widget.operations.restoreBackup(snapshot);
        if (mounted) setState(() => _message = 'Database restored.');
      }
    } on FormatException {
      if (mounted) {
        setState(() => _message =
            'Could not read this backup. Choose a valid WebexLite ZIP.');
      }
    } catch (_) {
      if (mounted) {
        setState(() => _message = action == DatabaseBackupAction.export
            ? 'Could not export the database. Try again.'
            : 'Restore could not finish. Keep your backup and restart the app before trying again.');
      }
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  @override
  Widget build(BuildContext context) => PopScope(
      canPop: !_busy,
      child: AlertDialog(
          title: const Text('Database backup'),
          content: SizedBox(
              width: 400,
              child: SingleChildScrollView(
                  child: Column(mainAxisSize: MainAxisSize.min, children: [
                const Text(
                    'Export or restore all saved app databases. ZIP files '
                    'include account credentials and are not encrypted.'),
                const SizedBox(height: 20),
                FilledButton.icon(
                    onPressed:
                        _busy ? null : () => _run(DatabaseBackupAction.export),
                    icon: const Icon(Icons.upload_file_outlined),
                    label: const Text('Export ZIP')),
                const SizedBox(height: 12),
                OutlinedButton.icon(
                    onPressed: _busy || !widget.operations.canImport
                        ? null
                        : () => _run(DatabaseBackupAction.import),
                    icon: const Icon(Icons.file_download_outlined),
                    label: const Text('Import ZIP')),
                if (!widget.operations.canImport)
                  const Padding(
                      padding: EdgeInsets.only(top: 12),
                      child:
                          Text('Import is available on the sign-in screen.')),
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
