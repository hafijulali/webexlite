import 'package:flutter/material.dart';

import '../../../custom/widgets/database_backup_dialog.dart';

ListTile exportToJson(BuildContext context) {
  return ListTile(
    leading: const Icon(Icons.upload_file_outlined),
    title: const Text('Export To JSON'),
    onTap: () => showDatabaseBackupDialog(context,
        initialAction: DatabaseBackupAction.exportJson),
  );
}
