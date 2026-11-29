import 'package:flutter/foundation.dart';
import 'package:packer/notifications/notification_platform_native.dart'
    as packer;

import 'notification_platform.dart';
import 'notification_platform_macos.dart';

NotificationPlatform createNotificationPlatform() =>
    defaultTargetPlatform == TargetPlatform.macOS
        ? MacosNotificationPlatform()
        : NativeNotificationPlatform();

/// App-specific channel/resource configuration; reusable behavior is in Packer.
class NativeNotificationPlatform extends packer.NativeNotificationPlatform {
  NativeNotificationPlatform()
      : super(
            options: const NotificationPlatformOptions(
                channelKey: 'basic_channel',
                channelName: 'Messages',
                channelDescription: 'WebexLite incoming messages',
                androidIcon: 'resource://drawable/res_notification_icon'));
}
