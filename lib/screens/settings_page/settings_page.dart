import 'package:webexapis/webexapis.dart';
import 'package:provider/provider.dart';

import 'package:packer/logging/file_logger.dart';
import 'log_viewer_page.dart';
import 'package:flutter/material.dart';
import 'package:packer/utils/package_utils.dart';
import 'package:packer/widgets/app_bar.dart';
import 'package:packer/widgets/snack_bar.dart';
import 'package:url_launcher/url_launcher_string.dart';

import '../../../init.dart';
import '../../core/constants/constants.dart';
import '../../core/services/notification_platform.dart';
import '../../core/services/message_notifications.dart';
import '../../core/services/chat_notification_preferences.dart';
import '../../core/services/app_update_controller.dart';
import '../../core/services/app_updates.dart';
import 'app_updates_page.dart';
import 'app_theme/app_theme.dart';
import 'chat_notification_settings.dart';
import 'thread_expansion_settings.dart';
import '../accounts_page/accounts_page.dart';
import '../accounts_page/account_action_errors.dart';

import 'blocked_list/blocked_list.dart';
import 'export_database/export_database.dart';
import 'export_database/export_json.dart';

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
  int _cacheExpiryTime = 60; // Default to 60 minutes

  ListTile _cacheExpiryTimeDropdown(BuildContext context) {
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

    List<DropdownMenuEntry<int>> dropdownMenuEntries() {
      final List<DropdownMenuEntry<int>> menuItems = List.empty(growable: true);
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
          DropdownMenuEntry<int>(
            value: value,
            label: text,
          ),
        );
      }
      return menuItems;
    }

    return ListTile(
      leading: const Icon(Icons.timer),
      title: const Text('Cache Expiry Time'),
      trailing: SizedBox(
        width: Constants().settingsTileWidgetWidth,
        child: DropdownMenu<int>(
          hintText: _cacheExpiryTime.toString(),
          dropdownMenuEntries: dropdownMenuEntries(),
          onSelected: (value) {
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
      ),
    );
  }

  SwitchListTile _enableDebugLogs(BuildContext context) {
    return SwitchListTile(
      title: const Text('Enable app debug logs'),
      subtitle: const Text('Warning, may contain sensitive data'),
      value: enableDebug,
      onChanged: (bool value) {
        setState(() {
          enableDebug = value;
        });
        if (enableDebug) {
          logger?.log("Debug logs enabled", source: 'SettingsPage');
          context.read<WebexApis>().apiClient.enableDebugLogs();
        } else {
          logger?.log("Debug logs disabled", source: 'SettingsPage');
          context.read<WebexApis>().apiClient.disableDebugLogs();
        }
      },
      secondary: const Icon(Icons.design_services_outlined),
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
      title: const Text('Sign Out'),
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
                      child: const Text('Sign Out'),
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
            if (accounts != null && !accounts.legacyMode) {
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

  ListTile _buildInfo(BuildContext context) {
    return ListTile(
      leading: const Icon(Icons.mobile_friendly_outlined),
      title: Text('App Version : $appVersion'),
      onTap: () async {
        logger?.debug("opening app codebase url", source: 'SettingsPage');
        await launchUrlString(Constants().appCodebase);
      },
    );
  }

  @override
  void initState() {
    super.initState();
    logger?.debug("initState", source: 'SettingsPage');
    getAppVersion().then((String version) {
      if (mounted) setState(() => appVersion = version);
    });
    _cacheExpiryTime =
        settingsDatabase?.get(Constants().cacheExpiryTimeSettingsKey) ??
            60; // Default to 60 minutes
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

  List<Widget> _widgetsTiles(BuildContext context) {
    return <Widget>[
      if (accountCoordinator != null) ...[
        ListTile(
            leading: const Icon(Icons.manage_accounts_outlined),
            title: const Text('Accounts'),
            subtitle: const Text('Add, switch, or sign out of an account'),
            onTap: () => Navigator.of(context).push(
                MaterialPageRoute<void>(builder: (_) => const AccountsPage()))),
        const SizedBox(height: 16),
      ],
      appTheme(context),
      const SizedBox(height: 16),
      const ThreadExpansionSettings(),
      const SizedBox(height: 16),
      ChatNotificationSettings(
        preferences:
            widget.notificationPreferences ?? chatNotificationPreferences,
        notifications: _notifications,
        accountId: widget.accountId,
      ),
      const SizedBox(height: 16),
      maxItemsLimit(context),
      const SizedBox(height: 16),
      _cacheExpiryTimeDropdown(context),
      const SizedBox(height: 16),
      exportDatabase(context),
      const SizedBox(height: 16),
      exportToJson(context),
      const SizedBox(height: 16),
      importDatabase(context),
      const SizedBox(height: 16),
      landingPage(context),
      const SizedBox(height: 16),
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
      const SizedBox(height: 16),
      const Divider(),
      const SizedBox(height: 16),
      const Text('Troubleshooting',
          style: TextStyle(fontWeight: FontWeight.bold)),
      const SizedBox(height: 16),
      _enableDebugLogs(context),
      const SizedBox(height: 16),
      _viewLogs(context),
      const SizedBox(height: 16),
      _exportLogs(context),
      const SizedBox(height: 16),
      _enableNotifications(context),
      const SizedBox(height: 16),
      _sendTestNotification(context),
      const SizedBox(height: 16),
      const Divider(),
      const SizedBox(height: 16),
      _signOut(context),
      const SizedBox(height: 16),
      ListTile(
        key: const ValueKey('settings-app-updates'),
        leading: const Icon(Icons.system_update_outlined),
        title: const Text('App updates'),
        onTap: () => Navigator.of(context).push(MaterialPageRoute<void>(
            builder: (_) => AppUpdatesPage(updates: widget.updates ?? appUpdates))),
      ),
      const SizedBox(height: 16),
      _buildInfo(context),
    ];
  }

  @override
  Widget build(BuildContext context) {
    currentPath = Constants().settingsPageRoute;
    logger?.debug("Building", source: 'SettingsPage');
    return Scaffold(
      appBar: PackerAppBar(
        leading: const BackButton(),
        actions: const [],
        center: Text(Constants().settingsPageRoute.substring(1)),
      ),
      body: Padding(
        padding: const EdgeInsets.all(16),
        child: ListView(children: _widgetsTiles(context)),
      ),
    );
  }
}
