import 'package:flutter/services.dart';

import 'notification_platform.dart';

/// Uses Runner's UNUserNotificationCenter bridge, not the Awesome macOS stub.
class MacosNotificationPlatform implements NotificationPlatform {
  static const _channel = MethodChannel('webexlite/macos_notifications');
  final _prefix =
      'webexlite.${DateTime.now().microsecondsSinceEpoch.toRadixString(16)}';
  final _clicks = <String, void Function()>{};
  var _nextId = 0;
  var _generation = 0;
  var _available = false;

  @override
  bool get isForeground => true; // The page checks native window lifecycle.

  @override
  Future<void> initialize() async {
    _channel.setMethodCallHandler((call) async {
      if (call.method == 'clicked' && call.arguments is String) {
        _clicks.remove(call.arguments)?.call();
      }
    });
    try {
      _available = await _channel.invokeMethod<bool>('initialize') ?? false;
    } catch (_) {
      _available = false;
    }
  }

  Future<NotificationPermission> _permission(String method) async {
    if (!_available) return NotificationPermission.unsupported;
    try {
      return switch (await _channel.invokeMethod<String>(method)) {
        'granted' => NotificationPermission.granted,
        'denied' => NotificationPermission.denied,
        _ => NotificationPermission.notRequested,
      };
    } catch (_) {
      return NotificationPermission.unsupported;
    }
  }

  @override
  Future<NotificationPermission> getPermission() => _permission('permission');

  @override
  Future<NotificationPermission> requestPermission() =>
      _permission('requestPermission');

  @override
  Future<NotificationDelivery> show(NotificationContent content) async {
    final generation = _generation;
    final permission = await getPermission();
    if (generation != _generation) return NotificationDelivery.failed;
    switch (permission) {
      case NotificationPermission.unsupported:
        return NotificationDelivery.unsupported;
      case NotificationPermission.denied:
        return NotificationDelivery.denied;
      case NotificationPermission.notRequested:
        return NotificationDelivery.permissionRequired;
      case NotificationPermission.granted:
        break;
    }
    final id = '$_prefix.$generation.${++_nextId}';
    _clicks[id] = content.onClick ?? () {};
    try {
      if (_clicks.length > 64) {
        final oldest = _clicks.keys.first;
        _clicks.remove(oldest);
        await _channel.invokeMethod<void>('cancel', oldest);
      }
      if (generation != _generation) {
        _clicks.remove(id);
        return NotificationDelivery.failed;
      }
      final accepted = await _channel.invokeMethod<bool>('show', {
        'id': id,
        'title': content.title,
        'body': content.body,
      });
      if (generation != _generation) {
        _clicks.remove(id);
        await _channel.invokeMethod<void>('cancel', id);
        return NotificationDelivery.failed;
      }
      if (accepted != true) _clicks.remove(id);
      return accepted == true
          ? NotificationDelivery.submitted
          : NotificationDelivery.failed;
    } catch (_) {
      _clicks.remove(id);
      return NotificationDelivery.failed;
    }
  }

  @override
  Future<void> clear() async {
    ++_generation;
    _clicks.clear();
    if (_available) {
      try {
        await _channel.invokeMethod<void>('clear');
      } catch (_) {/* Optional platform capability must not block sign-out. */}
    }
  }
}
