import '../../core/theme/material_compat.dart';

Future<bool> confirmRecoveryAction(
  BuildContext context, {
  required String action,
  required String effect,
  String? requiredText,
}) async {
  var typed = '';
  final confirmed = await showDialog<bool>(
    context: context,
    builder: (context) => StatefulBuilder(
      builder: (context, update) => AlertDialog(
        scrollable: true,
        title: Text('$action?'),
        content: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Text(effect),
            if (requiredText != null) ...[
              const SizedBox(height: 12),
              TextField(
                autofocus: true,
                decoration: InputDecoration(
                  labelText: 'Type $requiredText to confirm',
                ),
                onChanged: (value) => update(() => typed = value),
              ),
            ],
          ],
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(context, false),
            child: const Text('Cancel'),
          ),
          FilledButton(
            onPressed: requiredText == null || typed == requiredText
                ? () => Navigator.pop(context, true)
                : null,
            child: Text(action),
          ),
        ],
      ),
    ),
  );
  return confirmed == true;
}
