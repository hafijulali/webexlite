import '../../core/theme/material_compat.dart';
import 'package:flutter/services.dart';

import '../../core/services/chat_notification_preferences.dart';
import '../../core/services/meeting_notifications.dart';
import '../../core/services/message_notifications.dart';
import '../../core/services/notification_platform.dart';
import 'chat_notification_settings.dart';
import 'settings_choice_tile.dart';

class NotificationsPage extends StatefulWidget {
  const NotificationsPage({
    super.key,
    required this.preferences,
    required this.notifications,
    this.accountId,
  });

  final ChatNotificationPreferences preferences;
  final MessageNotifications notifications;
  final String? accountId;

  @override
  State<NotificationsPage> createState() => _NotificationsPageState();
}

class _NotificationsPageState extends State<NotificationsPage>
    with WidgetsBindingObserver {
  int? _lead;
  String? _messageTone;
  String? _meetingTone;
  bool _saving = false;

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
    _readSettings();
  }

  @override
  void dispose() {
    WidgetsBinding.instance.removeObserver(this);
    super.dispose();
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    if (state == AppLifecycleState.resumed) _readSettings();
  }

  Future<void> _readSettings() async {
    if (!MeetingNotifications.supported) return;
    try {
      await widget.notifications.platform.initialize();
      final settings = await MeetingNotifications.channel
          .invokeMapMethod<String, Object>('settings');
      if (!mounted || settings == null) return;
      setState(() {
        _lead = settings['lead'] as int?;
        _messageTone = settings['messageTone'] as String?;
        _meetingTone = settings['meetingTone'] as String?;
      });
    } on PlatformException {
      // Device-specific controls remain unavailable.
    } on MissingPluginException {
      // Device-specific controls remain unavailable.
    }
  }

  Future<void> _deviceAction(String method, Object value) async {
    try {
      await MeetingNotifications.channel.invokeMethod<void>(method, value);
    } on PlatformException {
      if (mounted) {
        ScaffoldMessenger.of(context).showSnackBar(
          const SnackBar(
              content: Text('Could not change notification settings.')),
        );
      }
    } on MissingPluginException {
      await _readSettings();
    }
  }

  Future<void> _saveLead(int? lead) async {
    if (lead == null || _saving) return;
    setState(() => _saving = true);
    await _deviceAction('setLead', lead);
    await _readSettings();
    if (mounted) setState(() => _saving = false);
  }

  Widget _section(String title) => Padding(
        padding: const EdgeInsets.fromLTRB(16, 16, 16, 8),
        child: Semantics(
          header: true,
          child: Text(title, style: Theme.of(context).textTheme.titleSmall),
        ),
      );

  Widget _tone(String title, String? value, String kind) => ListTile(
        leading: const Icon(Icons.music_note_outlined),
        title: Text(title),
        subtitle: Text(value ?? 'Unavailable on this device'),
        trailing: value == null ? null : const Icon(Icons.chevron_right),
        onTap: value == null ? null : () => _deviceAction('openTone', kind),
      );

  @override
  Widget build(BuildContext context) => Scaffold(
        appBar: AppBar(title: const Text('Notifications')),
        body: ListView(
          padding: const EdgeInsets.all(16),
          children: [
            _section('Messages'),
            ChatNotificationSettings(
              preferences: widget.preferences,
              notifications: widget.notifications,
              accountId: widget.accountId,
            ),
            _tone('Message tone', _messageTone, 'message'),
            _section('Meetings'),
            _tone('Meeting tone', _meetingTone, 'meeting'),
            SettingsChoiceTile(
              icon: Icons.timer_outlined,
              title: 'Meeting reminder lead time',
              control: SettingsDropdown<int>(
                value: _lead,
                hint: 'Unavailable',
                items: [
                  for (final lead in MeetingNotifications.leadOptions)
                    DropdownMenuItem(
                      value: lead,
                      child: Text(lead == 0 ? 'Off' : '$lead minutes'),
                    ),
                ],
                onChanged: _lead != null && !_saving ? _saveLead : null,
              ),
            ),
            _section('Device'),
            _enableNotifications(context),
            _sendTestNotification(context),
          ],
        ),
      );

  ListTile _sendTestNotification(BuildContext context) {
    return ListTile(
      leading: const Icon(Icons.notification_add_outlined),
      title: const Text('Send Test Notification'),
      subtitle: const Text('Show a local notification on this device.'),
      onTap: () async {
        final result = await widget.notifications.sendTest();
        if (!context.mounted) return;
        ScaffoldMessenger.of(context).showSnackBar(SnackBar(
            content: Text(switch (result) {
          NotificationDelivery.submitted =>
            'Notification submitted. Device settings may silence it.',
          NotificationDelivery.permissionRequired =>
            'Choose Enable notifications first.',
          NotificationDelivery.denied =>
            'Notifications are blocked. Allow them in browser or system settings.',
          NotificationDelivery.unsupported =>
            'Notifications are unavailable on this device or app session.',
          NotificationDelivery.failed =>
            'Could not submit a notification. Check View Logs and device notification settings.',
        })));
      },
    );
  }

  ListTile _enableNotifications(BuildContext context) => ListTile(
        leading: const Icon(Icons.notifications_active_outlined),
        title: const Text('Enable notifications'),
        subtitle: const Text('Allow incoming message alerts on this device.'),
        onTap: () async {
          final permission = await widget.notifications.enable();
          if (!context.mounted) return;
          ScaffoldMessenger.of(context).showSnackBar(SnackBar(
              content: Text(switch (permission) {
            NotificationPermission.granted =>
              'Notifications enabled. You can send a test notification.',
            NotificationPermission.denied =>
              'Notifications are blocked. Allow them in browser or system settings.',
            NotificationPermission.notRequested =>
              'Permission was not granted. You can try again.',
            NotificationPermission.unsupported =>
              'Notifications are unavailable on this device or app session.',
          })));
        },
      );
}
