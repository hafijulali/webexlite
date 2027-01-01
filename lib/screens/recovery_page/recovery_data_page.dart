import '../../custom/widgets/database_backup_dialog.dart';

import '../../core/theme/material_compat.dart';

enum RecoveryDataAction { import, export }

enum RecoveryDataProblem {
  incompatible(
    'Choose a complete WebexLite backup ZIP or a supported encrypted backup.',
  ),
  locked(
    'Another WebexLite process holds the writer lock. Close it before trying again.',
  ),
  unavailable(
    'The selected data or destination is unavailable. Existing data was preserved.',
  ),
  vault(
    'The device’s account catalog key is unavailable. The current profile was preserved.',
  ),
  partial(
    'The export could not finish. A file at the chosen destination may be incomplete.',
  ),
  interrupted(
    'The backup could not be installed. The previous profile is still available.',
  ),
  password('Use a password with at least 12 characters.'),
  invalidPassword('The backup is damaged or the password is incorrect.');

  const RecoveryDataProblem(this.message);
  final String message;
}

class RecoveryDataException implements Exception {
  const RecoveryDataException(this.problem);
  final RecoveryDataProblem problem;
}

abstract interface class RecoveryImport {
  String get description;
  Future<void> apply();
}

abstract interface class RecoveryDataOperations {
  bool get supportsSalvage;
  bool get supportsLogicalExport;
  Future<bool> exportLogical(String password);
  Future<RecoveryImport?> chooseImport(Future<String?> Function() password);
  Future<List<String>> salvageChoices();
  Future<bool> exportSalvage(String type, String password);
  Future<bool> protectBackup(String password);
}

class RecoveryDataPage extends StatefulWidget {
  const RecoveryDataPage({
    super.key,
    required this.action,
    this.operations,
    this.standalone = false,
  });

  final RecoveryDataAction action;
  final RecoveryDataOperations? operations;
  final bool standalone;

  @override
  State<RecoveryDataPage> createState() => _RecoveryDataPageState();
}

class _RecoveryDataPageState extends State<RecoveryDataPage> {
  bool _busy = false;
  bool _confirming = false;
  String? _message;
  RecoveryImport? _preview;
  @override
  void initState() {
    super.initState();
    if (!widget.standalone &&
        widget.action == RecoveryDataAction.import &&
        widget.operations != null) {
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (mounted) _run(_chooseImport);
      });
    }
  }

  Future<String?> _password({required bool encrypting}) async {
    var password = '';
    return showDialog<String>(
      context: context,
      builder: (context) => AlertDialog(
        title: Text(
          encrypting ? 'Protect the export' : 'Open encrypted backup',
        ),
        content: TextField(
          autofocus: true,
          obscureText: true,
          enableSuggestions: false,
          autocorrect: false,
          onChanged: (value) => password = value,
          decoration: InputDecoration(
            labelText: encrypting
                ? 'Password (at least 12 characters)'
                : 'Backup password',
          ),
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(context),
            child: const Text('Cancel'),
          ),
          FilledButton(
            onPressed: () => Navigator.pop(context, password),
            child: Text(encrypting ? 'Continue' : 'Open backup'),
          ),
        ],
      ),
    );
  }

  Future<void> _run(Future<String> Function() action) async {
    if (_busy) return;
    setState(() {
      _busy = true;
      _message = null;
    });
    try {
      final result = await action();
      if (mounted) setState(() => _message = result);
    } on RecoveryDataException catch (failure) {
      if (mounted) setState(() => _message = failure.problem.message);
    } catch (_) {
      if (mounted) {
        setState(() => _message = RecoveryDataProblem.unavailable.message);
      }
    } finally {
      if (mounted) {
        setState(() {
          _busy = false;
          _confirming = false;
        });
      }
    }
  }

  Future<String> _chooseImport() async {
    if (widget.standalone) setState(() => _preview = null);
    final preview = await widget.operations!.chooseImport(
      () => _password(encrypting: false),
    );
    if (preview == null || !mounted) return 'Import canceled.';
    if (widget.standalone) {
      setState(() => _preview = preview);
      return 'Backup verified. Review the preview before applying.';
    }
    return _applyImport(preview);
  }

  Future<String> _applyImport(RecoveryImport preview) async {
    setState(() => _confirming = true);
    final confirmed = await confirmBackupReplacement(
      context,
      preview: preview.description,
      description:
          'WebexLite will verify a separate profile and keep your current profile as a rollback copy.',
    );
    if (!confirmed || !mounted) return 'Import canceled.';
    setState(() => _confirming = false);
    await preview.apply();
    if (mounted && widget.standalone) setState(() => _preview = null);
    return 'Backup installed. Close recovery and open WebexLite normally.';
  }

  Future<String> _salvage() async {
    final options = await widget.operations!.salvageChoices();
    if (!mounted) return 'Export canceled.';
    if (options.isEmpty) return 'No supported salvage files are available.';
    final choice = await showDialog<String>(
      context: context,
      builder: (context) => SimpleDialog(
        title: const Text('Choose one local file'),
        children: [
          for (final label in options)
            SimpleDialogOption(
              onPressed: () => Navigator.pop(context, label),
              child: Text(label),
            ),
          SimpleDialogOption(
            onPressed: () => Navigator.pop(context),
            child: const Text('Cancel'),
          ),
        ],
      ),
    );
    if (choice == null || !mounted) return 'Export canceled.';
    final password = await _password(encrypting: true);
    if (password == null) return 'Export canceled.';
    final complete = await widget.operations!.exportSalvage(choice, password);
    return complete
        ? 'Encrypted salvage saved. Keep the password with your recovery information.'
        : 'Export canceled.';
  }

  Future<String> _protect() async {
    final password = await _password(encrypting: true);
    if (password == null) return 'Export canceled.';
    final complete = await widget.operations!.protectBackup(password);
    return complete ? 'Encrypted WebexLite backup saved.' : 'Export canceled.';
  }

  Future<String> _logicalExport() async {
    final password = await _password(encrypting: true);
    if (password == null) return 'Export canceled.';
    return await widget.operations!.exportLogical(password)
        ? 'Encrypted WebexLite backup saved.'
        : 'Export canceled.';
  }

  @override
  Widget build(BuildContext context) {
    final importing = widget.action == RecoveryDataAction.import;
    final title = Text(importing ? 'Import data' : 'Export data');
    final preview = _preview;
    final children = <Widget>[
      if (widget.operations == null)
        const Text('Local recovery transfer is unavailable on this platform.')
      else if (importing) ...[
        Text(
          widget.standalone
              ? 'Select a local WebexLite backup. Inspection leaves the active profile untouched. Applying a backup requires a second confirmation.'
              : 'Choose a complete WebexLite backup.',
        ),
        OutlinedButton(
          onPressed: _busy ? null : () => _run(_chooseImport),
          child: const Text('Choose local backup'),
        ),
        if (preview != null) ...[
          Text(preview.description),
          FilledButton(
            onPressed: _busy ? null : () => _run(() => _applyImport(preview)),
            child: const Text('Review and apply'),
          ),
        ],
      ] else ...[
        if (widget.operations!.supportsLogicalExport)
          FilledButton(
            onPressed: _busy ? null : () => _run(_logicalExport),
            child: const Text('Export encrypted database backup'),
          ),
        if (widget.operations!.supportsSalvage) ...[
          const Text(
            'A live logical export requires a usable database. '
            'Recovery can save one selected store as encrypted opaque '
            'bytes for recovery analysis. Import accepts complete backups.',
          ),
          FilledButton(
            onPressed: _busy ? null : () => _run(_salvage),
            child: const Text('Encrypted salvage export'),
          ),
        ],
        OutlinedButton(
          onPressed: _busy ? null : () => _run(_protect),
          child: const Text('Encrypt an existing backup ZIP'),
        ),
      ],
      if (_busy && !_confirming) const LinearProgressIndicator(),
      if (_message != null) Text(_message!),
    ];
    if (widget.standalone) {
      return PopScope(
        canPop: !_busy,
        child: Scaffold(
          appBar: AppBar(title: title),
          body: ListView(padding: const EdgeInsets.all(24), children: children),
        ),
      );
    }
    return PopScope(
      canPop: !_busy,
      child: AlertDialog(
        title: title,
        scrollable: true,
        content: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: children,
        ),
        actions: [
          TextButton(
            onPressed: _busy ? null : () => Navigator.pop(context),
            child: const Text('Close'),
          ),
        ],
      ),
    );
  }
}
