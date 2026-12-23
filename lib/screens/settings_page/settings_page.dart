import 'package:packer/logging/file_logger.dart';
import 'log_viewer_page.dart';
import 'package:flutter/material.dart';
import 'package:packer/widgets/snack_bar.dart';

import '../../../init.dart';
import '../../core/constants/constants.dart';
import '../../core/services/cache_strategy.dart';
import '../../core/services/important_updates_interval.dart';
import '../../core/services/notification_platform.dart';
import '../../core/services/message_notifications.dart';
import '../../core/services/chat_notification_preferences.dart';
import '../../core/services/app_update_controller.dart';
import '../../core/services/app_updates.dart';
import 'app_updates_page.dart';
import 'settings_choice_tile.dart';
import 'app_theme/app_theme.dart';
import 'chat_notification_settings.dart';
import 'thread_expansion_settings.dart';
import '../accounts_page/accounts_page.dart';
import '../accounts_page/account_action_errors.dart';

import 'blocked_list/blocked_list.dart';
import 'export_database/export_database.dart';

import 'import_database/import_database.dart';
import 'items_limit/items_limit.dart';
import 'landing_page/landing_page.dart';

class SettingsPage extends StatefulWidget {
  const SettingsPage(
      {super.key,
      this.notifications,
      this.notificationPreferences,
      this.updates,
      this.accountId});
  final MessageNotifications? notifications;
  final ChatNotificationPreferences? notificationPreferences;
  final AppUpdateController? updates;
  final String? accountId;

  @override
  State<SettingsPage> createState() => _SettingsPageState();
}

class _SettingsPageState extends State<SettingsPage> {
  MessageNotifications get _notifications =>
      widget.notifications ?? messageNotifications;
  late int _cacheExpiryTime;

  Widget _cacheExpiryTimeDropdown(BuildContext context) {
    final List<int> expiryOptions = [
      1, // 1 minute
      5, // 5 minutes
      15, // 15 minutes
      30, // 30 minutes
      60, // 1 hour
      120, // 2 hours
      240, // 4 hours
      480, // 8 hours
    ];

    List<DropdownMenuItem<int>> dropdownMenuItems() {
      final List<DropdownMenuItem<int>> menuItems = List.empty(growable: true);
      for (final int value in expiryOptions) {
        String text;
        if (value < 60) {
          text = '$value minutes';
        } else if (value == 60) {
          text = '1 hour';
        } else {
          text = '${value ~/ 60} hours';
        }
        menuItems.add(
          DropdownMenuItem<int>(
            value: value,
            child: Text(text),
          ),
        );
      }
      return menuItems;
    }

    return SettingsChoiceTile(
      icon: Icons.timer_outlined,
      title: 'Cache refresh interval',
      control: SettingsDropdown<int>(
        value:
            expiryOptions.contains(_cacheExpiryTime) ? _cacheExpiryTime : null,
        items: dropdownMenuItems(),
        onChanged: (value) {
          if (value != null) {
            logger?.debug("setting cache expiry time to $value minutes",
                source: 'SettingsPage');
            setState(() {
              _cacheExpiryTime = value;
              settingsDatabase?.put(
                  Constants().cacheExpiryTimeSettingsKey, value);
            });
          }
        },
      ),
    );
  }

  Widget _enableDebugLogs(BuildContext context) {
    return SettingsSwitchTile(
      title: 'Enable app debug logs',
      description: 'Warning, may contain sensitive data',
      value: enableDebug,
      onChanged: (bool value) {
        setState(() {
          enableDebug = value;
        });
        if (enableDebug) {
          logger?.log("Debug logs enabled", source: 'SettingsPage');
        } else {
          logger?.log("Debug logs disabled", source: 'SettingsPage');
        }
      },
      icon: Icons.design_services_outlined,
    );
  }

  void _navigateToLogin(BuildContext context) {
    Navigator.pushNamedAndRemoveUntil(
      context,
      Constants().loginPageRoute,
      (route) => false,
    );
  }

  ListTile _signOut(BuildContext context) {
    return ListTile(
      leading: const Icon(Icons.logout),
      title: const Text('Sign out'),
      onTap: () async {
        final accounts = accountCoordinator;
        final uid = accounts?.activeUid;
        final generation = currentAccountGeneration;
        if (accounts?.busy == true) {
          return;
        }
        logger?.debug("signing out", source: 'SettingsPage');
        final bool confirmSignOut = await showDialog(
              context: context,
              builder: (BuildContext context) {
                return AlertDialog(
                  title: const Text('Confirm Sign Out'),
                  content: const Text(
                      'Sign out of this account? Its saved data will remain on this device.'),
                  actions: <Widget>[
                    TextButton(
                      onPressed: () => Navigator.of(context).pop(false),
                      child: const Text('Cancel'),
                    ),
                    TextButton(
                      onPressed: () => Navigator.of(context).pop(true),
                      child: const Text('Sign out'),
                    ),
                  ],
                );
              },
            ) ??
            false;

        if (confirmSignOut &&
            context.mounted &&
            generation == currentAccountGeneration) {
          try {
            if (accounts != null) {
              if (uid != null) {
                await accounts.signOut(uid);
              }
              return;
            }
            await signOutServices();
            if (context.mounted) {
              _navigateToLogin(context);
            }
          } catch (_) {
            if (context.mounted) {
              ScaffoldMessenger.of(context).showSnackBar(const SnackBar(
                  content:
                      Text('Could not sign out this account. Try again.')));
            } else {
              showAccountActionFailure(
                  'Could not sign out this account. Try again.');
            }
          }
        }
      },
    );
  }

  @override
  void initState() {
    super.initState();
    logger?.debug("initState", source: 'SettingsPage');
    _cacheExpiryTime = CacheStrategy.shortMinutes(settingsDatabase);
  }

  ListTile _viewLogs(BuildContext context) {
    return ListTile(
      leading: const Icon(Icons.plagiarism_outlined),
      title: const Text(
        'View Logs',
        style: TextStyle(fontFamily: 'RobotoMono'),
      ),
      onTap: () {
        if (logger is FileLogger) {
          Navigator.push(
            context,
            MaterialPageRoute(
              builder: (context) =>
                  LogViewerPage(fileLogger: logger as FileLogger),
            ),
          );
        } else {
          showSnackbar('Log viewing is only available with FileLogger.');
        }
      },
    );
  }

  ListTile _exportLogs(BuildContext context) {
    return ListTile(
      leading: const Icon(Icons.bug_report_outlined),
      title: const Text('Export Logs'),
      onTap: () async {
        final result = await logger?.exportLogs();
        if (!mounted) return;
        showSnackbar(result ?? 'Failed to export logs.');
      },
    );
  }

  ListTile _sendTestNotification(BuildContext context) {
    return ListTile(
      leading: const Icon(Icons.notification_add_outlined),
      title: const Text('Send Test Notification'),
      subtitle: const Text('Show a local notification on this device.'),
      onTap: () async {
        final result = await _notifications.sendTest();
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
          final permission = await _notifications.enable();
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

  Widget _importantUpdatesInterval() {
    final store = accountPreferencesDatabase;
    final generation = currentAccountGeneration;
    final available = store?.isOpen == true;
    return StreamBuilder(
      stream: available ? store!.watch(key: importantUpdatesIntervalKey) : null,
      builder: (context, _) => SettingsChoiceTile(
        icon: Icons.timer_outlined,
        title: 'Important Updates Interval',
        description: 'Get regular updates from your favorite chats.',
        control: SettingsDropdown<int>(
          value: importantUpdatesSeconds(store?.isOpen == true
              ? store!.get(importantUpdatesIntervalKey)
              : null),
          items: [
            for (final option in importantUpdatesIntervals.entries)
              DropdownMenuItem(value: option.key, child: Text(option.value)),
          ],
          onChanged: !available
              ? null
              : (seconds) async {
                  if (seconds == null ||
                      generation != currentAccountGeneration ||
                      !identical(store, accountPreferencesDatabase) ||
                      store?.isOpen != true ||
                      databaseRestoreInProgress.value ||
                      databaseRestoreNeedsRecovery) {
                    return;
                  }
                  try {
                    await store!.put(importantUpdatesIntervalKey, seconds);
                  } catch (_) {
                    if (!context.mounted ||
                        generation != currentAccountGeneration) {
                      return;
                    }
                    ScaffoldMessenger.of(context).showSnackBar(const SnackBar(
                        content: Text(
                            'Could not save Important Updates Interval.')));
                  }
                },
        ),
      ),
    );
  }

  Widget _section(BuildContext context, String title) => Padding(
        padding: const EdgeInsets.fromLTRB(16, 16, 16, 8),
        child: Semantics(
            header: true,
            child: Text(title, style: Theme.of(context).textTheme.titleSmall)),
      );

  List<Widget> _widgetsTiles(BuildContext context) {
    return <Widget>[
      if (accountCoordinator != null) ...[
        ListTile(
            leading: const Icon(Icons.manage_accounts_outlined),
            title: const Text('Accounts'),
            subtitle: const Text('Add, switch, or sign out of an account'),
            onTap: () => Navigator.of(context).push(
                MaterialPageRoute<void>(builder: (_) => const AccountsPage()))),
      ],
      _section(context, 'Preferences'),
      appTheme(context),
      landingPage(context),
      const ThreadExpansionSettings(),
      ChatNotificationSettings(
        preferences:
            widget.notificationPreferences ?? chatNotificationPreferences,
        notifications: _notifications,
        accountId: widget.accountId,
      ),
      _enableNotifications(context),
      _sendTestNotification(context),
      _section(context, 'Local data'),
      maxItemsLimit(context),
      _cacheExpiryTimeDropdown(context),
      _importantUpdatesInterval(),
      exportDatabase(context),
      importDatabase(context),
      ListTile(
        leading: const Icon(Icons.block),
        title: const Text('Blocked List'),
        onTap: () {
          Navigator.push(
            context,
            MaterialPageRoute(
              builder: (context) => const BlockedListPage(),
            ),
          );
        },
      ),
      const Divider(),
      _section(context, 'Troubleshooting'),
      _enableDebugLogs(context),
      _viewLogs(context),
      _exportLogs(context),
      const Divider(),
      _signOut(context),
      ListTile(
        key: const ValueKey('settings-app-updates'),
        leading: const Icon(Icons.info_outline),
        title: const Text('About'),
        onTap: () => Navigator.of(context).push(MaterialPageRoute<void>(
            builder: (_) =>
                AppUpdatesPage(updates: widget.updates ?? appUpdates))),
      ),
    ];
  }

  @override
  Widget build(BuildContext context) {
    currentPath = Constants().settingsPageRoute;
    logger?.debug("Building", source: 'SettingsPage');
    return Scaffold(
      appBar: AppBar(title: const Text('Settings')),
      body: Padding(
        padding: const EdgeInsets.all(16),
        child: ListView(children: _widgetsTiles(context)),
      ),
    );
  }
}
