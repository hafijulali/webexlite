import 'settings_choice_tile.dart';
import 'dart:async';

import 'package:flutter/material.dart';
import 'package:provider/provider.dart';
import 'package:webexapis/webexapis.dart';

import '../../core/services/chat_notification_preferences.dart';
import '../../core/services/message_notifications.dart';
import '../../init.dart' as app;

class ChatNotificationSettings extends StatefulWidget {
  const ChatNotificationSettings(
      {super.key,
      required this.preferences,
      required this.notifications,
      this.accountId});
  final ChatNotificationPreferences preferences;
  final MessageNotifications notifications;
  final String? accountId;

  @override
  State<ChatNotificationSettings> createState() =>
      _ChatNotificationSettingsState();
}

class _ChatNotificationSettingsState extends State<ChatNotificationSettings> {
  String? _accountId;
  WebexApis? _api;
  int _generation = 0;
  bool _saving = false;

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    _resolveAccount(context.watch<WebexApis?>());
  }

  @override
  void didUpdateWidget(ChatNotificationSettings oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.accountId != widget.accountId ||
        oldWidget.notifications != widget.notifications) {
      _resolveAccount(context.read<WebexApis?>());
    }
  }

  void _resolveAccount(WebexApis? api) {
    final generation = ++_generation;
    _api = api;
    _saving = false;
    final active = app.accountCoordinator?.currentContext;
    _accountId = widget.accountId ??
        (active != null && identical(active.api, api)
            ? active.account.userId
            : null);
    if (_accountId != null || api == null) return;
    unawaited(widget.notifications.identify(api).then((id) {
      if (!mounted ||
          generation != _generation ||
          !identical(_api, api) ||
          !identical(context.read<WebexApis?>(), api)) {
        return;
      }
      setState(() => _accountId = id);
    }));
  }

  Future<void> _save(bool enabled) async {
    final accountId = _accountId;
    if (accountId == null ||
        _saving ||
        !identical(_api, context.read<WebexApis?>())) {
      return;
    }
    final generation = _generation;
    setState(() => _saving = true);
    try {
      await widget.preferences.setGlobalEnabled(accountId, enabled);
    } catch (_) {
      if (mounted && generation == _generation) {
        ScaffoldMessenger.of(context).showSnackBar(const SnackBar(
            content: Text('Could not save notification preferences.')));
      }
    } finally {
      if (mounted && generation == _generation) setState(() => _saving = false);
    }
  }

  @override
  void dispose() {
    _generation++;
    super.dispose();
  }

  @override
  Widget build(BuildContext context) => ListenableBuilder(
        listenable: widget.preferences,
        builder: (context, _) => SettingsChoiceTile(
          icon: Icons.notifications_outlined,
          title: 'Chat notifications',
          description:
              'Default for this account. Room choices take precedence.',
          controlWidth: 200,
          control: DropdownButton<bool>(
            isExpanded: true,
            key: const ValueKey('chat-notifications-global'),
            value: _accountId == null
                ? null
                : widget.preferences.globalEnabled(_accountId!),
            hint: const Text('Account unavailable'),
            items: const [
              DropdownMenuItem(value: true, child: Text('Enabled')),
              DropdownMenuItem(value: false, child: Text('Disabled')),
            ],
            onChanged: _accountId == null || _saving
                ? null
                : (value) {
                    if (value != null) unawaited(_save(value));
                  },
          ),
        ),
      );
}
