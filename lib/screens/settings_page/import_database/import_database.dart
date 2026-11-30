import 'package:flutter/material.dart';

import '../../../custom/widgets/database_backup_dialog.dart';

ListTile importDatabase(BuildContext context) => ListTile(
    leading: const Icon(Icons.file_download_outlined),
    title: const Text('Import Database'),
    onTap: () => showDatabaseBackupDialog(context,
        initialAction: DatabaseBackupAction.import));
