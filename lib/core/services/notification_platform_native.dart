import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'package:awesome_notifications/awesome_notifications.dart' as awesome;

import 'notification_platform.dart';
import 'notification_platform_macos.dart';
import 'notification_tap_payload.dart';
import 'android_message_alerts.dart';
import 'app_logging.dart';
import 'apple_message_alerts.dart';
import 'background_message_alerts.dart' show MessageAlertPost;
import 'desktop_message_alerts_native.dart';

NativeNotificationPlatform? _activePlatform;
int _nextRoutedId = 1000000000;

@pragma('vm:entry-point')
Future<void> notificationActionReceived(awesome.ReceivedAction action) async {
  final target = NotificationTapPayload.parse(action.payload);
  if (target != null) {
    _activePlatform?._receive(target);
  } else if (action.payload?.length == 1 &&
      action.payload?.containsKey('data') == true) {
    // Existing in-process callbacks remain valid for legacy accounts and tests.
    _activePlatform?._legacyClicks.remove(action.payload?['data'])?.call();
  }
}

NotificationPlatform createNotificationPlatform() {
  if (defaultTargetPlatform == TargetPlatform.macOS) {
    return MacosNotificationPlatform();
  }
  return NativeNotificationPlatform();
}

/// The app owns durable routing; the shared Packer interface stays unchanged.
class NativeNotificationPlatform
    implements NotificationPlatform, NotificationIntentSource {
  final options = const NotificationPlatformOptions(
      channelKey: 'basic_channel',
      channelName: 'Messages',
      channelDescription: 'WebexLite incoming messages',
      androidIcon: 'resource://drawable/res_notification_icon');

  static const _androidAlerts = MethodChannel('webexlite/message_alert_work');

  awesome.NotificationChannel _messagesChannel() => awesome.NotificationChannel(
        channelKey: options.channelKey,
        channelName: options.channelName,
        channelDescription: options.channelDescription,
        importance: awesome.NotificationImportance.High,
      );

  final _plugin = awesome.AwesomeNotifications();
  final _routedIds = <int>{};
  final _legacyClicks = <String, void Function()>{};
  final _waiting = <NotificationTapPayload>[];
  void Function(NotificationTapPayload)? _intentHandler;
  Future<void>? _initialization;
  int _routeGeneration = 0;
  bool _available = false;
  NotificationPermission _permission = NotificationPermission.notRequested;

  @override
  bool get isForeground => true; // The page checks view/window lifecycle.

  @override
  void setIntentHandler(void Function(NotificationTapPayload)? handler) {
    _intentHandler = handler;
    if (handler == null) return;
    final waiting = _waiting.toList();
    _waiting.clear();
    for (final target in waiting) {
      handler(target);
    }
  }

  void _receive(NotificationTapPayload target) {
    final handler = _intentHandler;
    if (handler != null) {
      handler(target);
    } else {
      if (_waiting.length == 16) _waiting.removeAt(0);
      _waiting.add(target);
    }
  }

  @override
  Future<void> initialize() => _initialization ??= _initialize();

  Future<void> _initialize() async {
    if (isDesktopMessageAlertTarget) {
      await initializeDesktopMessageAlerts(_receive);
      return;
    }
    if (!const [TargetPlatform.android, TargetPlatform.iOS]
        .contains(defaultTargetPlatform)) {
      return;
    }
    initializeAndroidAlerts((raw) {
      final target = NotificationTapPayload.parse(raw);
      if (target != null) _receive(target);
    });
    final initialized = await _plugin.initialize(
        defaultTargetPlatform == TargetPlatform.android
            ? options.androidIcon
            : null,
        [_messagesChannel()]);
    if (!initialized) {
      return;
    }
    _activePlatform = this;
    _available = await _plugin.setListeners(
        onActionReceivedMethod: notificationActionReceived);
    if (!_available) return;
    // Consume startup explicitly; some native versions also deliver it through
    // the listener. The coordinator deduplicates both using the durable event ID.
    final initial = await _plugin.getInitialNotificationAction(
        removeFromActionEvents: true);
    if (initial != null) await notificationActionReceived(initial);
  }

  @override
  Future<NotificationPermission> getPermission() async {
    await initialize();
    if (isDesktopMessageAlertTarget) {
      if (!await desktopMessageAlertCapability()) {
        return NotificationPermission.unsupported;
      }
      return await desktopMessageAlertPermission()
          ? NotificationPermission.granted
          : NotificationPermission.denied;
    }
    if (!_available) return NotificationPermission.unsupported;
    return await _plugin.isNotificationAllowed()
        ? NotificationPermission.granted
        : (_permission == NotificationPermission.granted
            ? NotificationPermission.denied
            : _permission);
  }

  @override
  Future<NotificationPermission> requestPermission() async {
    if (isDesktopMessageAlertTarget) return getPermission();
    if (defaultTargetPlatform == TargetPlatform.android) {
      var failure = 'enable_prepare_failed';
      try {
        await initialize();
        final missingMessages = await _androidAlerts
            .invokeMethod<bool>('prepareNotificationChannels');
        if (missingMessages == true) {
          failure = 'messages_registration_failed';
          await _plugin.setChannel(_messagesChannel());
        }
        failure = 'enable_bridge_failed';
        final outcome = await _androidAlerts
            .invokeMethod<String>('enableNotificationChannels');
        if (outcome == 'granted') {
          _permission = NotificationPermission.granted;
        } else if (outcome == 'denied' &&
            !await _plugin.isNotificationAllowed()) {
          _permission = NotificationPermission.denied;
        }
        return switch (outcome) {
          'granted' => NotificationPermission.granted,
          'denied' => NotificationPermission.denied,
          'notRequested' => NotificationPermission.notRequested,
          _ => NotificationPermission.unsupported,
        };
      } catch (_) {
        logAndroidNotification('enable', {'result': failure});
        return NotificationPermission.unsupported;
      }
    }
    await initialize();
    if (!_available) return NotificationPermission.unsupported;
    _permission = await _plugin.requestPermissionToSendNotifications()
        ? NotificationPermission.granted
        : NotificationPermission.denied;
    return _permission;
  }

  @override
  Future<NotificationDelivery> show(NotificationContent content) async {
    final generation = _routeGeneration;
    await initialize();
    if (generation != _routeGeneration) return NotificationDelivery.failed;
    if (!_available && !isDesktopMessageAlertTarget) {
      return NotificationDelivery.unsupported;
    }
    final permission = await getPermission();
    if (generation != _routeGeneration) return NotificationDelivery.failed;
    switch (permission) {
      case NotificationPermission.granted:
        break;
      case NotificationPermission.unsupported:
        return NotificationDelivery.unsupported;
      case NotificationPermission.denied:
        return NotificationDelivery.denied;
      case NotificationPermission.notRequested:
        return NotificationDelivery.permissionRequired;
    }
    final deliveryKey =
        content is RoutedNotificationContent ? content.deliveryKey : null;
    if (isDesktopMessageAlertTarget) {
      if (content is! RoutedNotificationContent || deliveryKey == null) {
        return NotificationDelivery.unsupported;
      }
      final result = await postDesktopMessageAlert(deliveryKey, content.target,
          title: content.title,
          body: content.body,
          createdAt: content.createdAt);
      return generation != _routeGeneration ||
              result == MessageAlertPost.rejected
          ? NotificationDelivery.failed
          : NotificationDelivery.submitted;
    }
    int? reserved;
    if (deliveryKey != null) {
      reserved = defaultTargetPlatform == TargetPlatform.iOS
          ? await reserveAppleMessageAlert(deliveryKey)
          : await reserveAndroidAlert(deliveryKey);
    }
    if (generation != _routeGeneration) return NotificationDelivery.failed;
    if (reserved == 0) {
      if (defaultTargetPlatform == TargetPlatform.android) {
        logAndroidNotification('messages', {'result': 'deduplicated'});
      }
      return NotificationDelivery.submitted;
    }
    if (reserved != null && reserved < 0) return NotificationDelivery.failed;
    final id = reserved ?? ++_nextRoutedId;
    if (id > 2147483647) {
      return NotificationDelivery.failed;
    }
    if (content is! RoutedNotificationContent && content.onClick != null) {
      _legacyClicks['$id'] = content.onClick!;
    }
    try {
      final accepted = await _plugin.createNotification(
          content: awesome.NotificationContent(
        id: id,
        channelKey: options.channelKey,
        icon: defaultTargetPlatform == TargetPlatform.android
            ? options.androidIcon
            : null,
        title: content.title.replaceAll('<', '‹').replaceAll('>', '›'),
        // Awesome Notifications treats angle brackets as markup, even for
        // an already formatted preview. Keep literal tags visible as text.
        body: content.body.replaceAllMapped(
          RegExp(r'<[^>]*>'),
          (match) => match[0]!.replaceAll('<', '‹').replaceAll('>', '›'),
        ),
        payload: content is RoutedNotificationContent
            ? content.target.toMap()
            : {'data': '$id'},
      ));
      if (generation != _routeGeneration) {
        await _plugin.cancel(id);
        _legacyClicks.remove('$id');
        return NotificationDelivery.failed;
      }
      if (!accepted) {
        _legacyClicks.remove('$id');
        return NotificationDelivery.failed;
      }
      if (defaultTargetPlatform == TargetPlatform.android &&
          deliveryKey != null) {
        logAndroidNotification('messages', {'result': 'submitted'});
      }
      _routedIds.add(id);
      if (_routedIds.length > 64) {
        final oldest = _routedIds.first;
        await _plugin.cancel(oldest);
        _routedIds.remove(oldest);
        _legacyClicks.remove('$oldest');
      }
      return NotificationDelivery.submitted;
    } catch (_) {
      _legacyClicks.remove('$id');
      return NotificationDelivery.failed;
    }
  }

  @override
  Future<void> clear() async {
    ++_routeGeneration;
    _legacyClicks.clear();
    _waiting.clear();
    await initialize();
    if (!_available) return;
    // Unlike the callback adapter, this also removes OS items from prior runs.
    if (defaultTargetPlatform == TargetPlatform.android) {
      await _plugin.cancelNotificationsByChannelKey(options.channelKey);
      await clearAndroidDisplayedChat();
    } else {
      await _plugin.cancelAll();
    }
    _routedIds.clear();
  }
}
