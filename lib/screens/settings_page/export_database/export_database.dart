import 'package:flutter/material.dart';

import '../../../custom/widgets/database_backup_dialog.dart';

ListTile exportDatabase(BuildContext context) => ListTile(
    leading: const Icon(Icons.file_upload_outlined),
    title: const Text('Export database'),
    onTap: () => showDatabaseBackupDialog(context,
        initialAction: DatabaseBackupAction.chooseExport));
