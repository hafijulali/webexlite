import 'package:packer/notifications/notification_platform_web.dart' as packer;

import 'notification_platform.dart';

export 'package:packer/notifications/notification_platform_web.dart'
    show BrowserNotificationPlatform;

NotificationPlatform createNotificationPlatform() =>
    packer.BrowserNotificationPlatform();
