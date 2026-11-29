export 'package:packer/notifications/notification_platform.dart'
    hide createNotificationPlatform;

export 'notification_platform_native.dart'
    if (dart.library.js_interop) 'notification_platform_web.dart'
    show createNotificationPlatform;
