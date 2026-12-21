import 'package:flutter/services.dart';

import 'notification_platform.dart';
import 'notification_tap_payload.dart';

/// Uses Runner's UNUserNotificationCenter bridge, not the Awesome macOS stub.
class MacosNotificationPlatform
    implements NotificationPlatform, NotificationIntentSource {
  static const _channel = MethodChannel('webexlite/macos_notifications');
  final _prefix =
      'webexlite.${DateTime.now().microsecondsSinceEpoch.toRadixString(16)}';
  final _clicks = <String, void Function()>{};
  final _waiting = <NotificationTapPayload>[];
  void Function(NotificationTapPayload)? _intentHandler;
  Future<void>? _initialization;
  var _nextId = 0;
  var _generation = 0;
  var _available = false;

  @override
  bool get isForeground => true; // The page checks native window lifecycle.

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

  void _receive(dynamic arguments) {
    if (arguments is String) {
      _clicks.remove(arguments)?.call();
      return;
    }
    if (arguments is! Map) return;
    final raw = arguments['target'];
    if (raw is! Map ||
        raw.entries
            .any((entry) => entry.key is! String || entry.value is! String)) {
      return;
    }
    final target = NotificationTapPayload.parse(Map<String, String?>.from(raw));
    if (target == null) return;
    _clicks.remove(arguments['id']);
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
    _channel.setMethodCallHandler((call) async {
      if (call.method == 'clicked') _receive(call.arguments);
    });
    try {
      _available = await _channel.invokeMethod<bool>('initialize') ?? false;
      if (!_available) return;
      final pending =
          await _channel.invokeListMethod<dynamic>('takePendingActions');
      for (final action in pending?.take(16) ?? const []) {
        _receive(action);
      }
    } catch (_) {
      _available = false;
    }
  }

  Future<NotificationPermission> _permission(String method) async {
    await initialize();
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
        if (content is RoutedNotificationContent)
          'target': content.target.toMap(),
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
    // Capture a cold-start action before clearing native items. Initial null
    // account publication is not logout; the coordinator owns UID/epoch fences.
    await initialize();
    if (_available) {
      try {
        await _channel.invokeMethod<void>('clear');
      } catch (_) {/* Optional platform capability must not block sign-out. */}
    }
  }
}
