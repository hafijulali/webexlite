import 'dart:async';

import 'package:dio/dio.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'package:flutter/widgets.dart';

import '../accounts/account_model.dart';
import 'background_message_alerts.dart';
import 'notification_tap_payload.dart';

const _ui = MethodChannel('webexlite/desktop_message_alerts');
const _worker = MethodChannel('webexlite/desktop_message_alert_worker');
int _revision = 0;

bool get isDesktopMessageAlertTarget =>
    defaultTargetPlatform == TargetPlatform.windows ||
    defaultTargetPlatform == TargetPlatform.linux;

Future<T?> _foreground<T>(String method, [Object? arguments]) async {
  try {
    return await _ui.invokeMethod<T>(method, arguments).timeout(
          const Duration(seconds: 3),
        );
  } catch (_) {
    // An absent or unavailable optional native bridge fails closed.
    return null;
  }
}

Future<bool> desktopMessageAlertCapability() async =>
    isDesktopMessageAlertTarget &&
    await _foreground<bool>('capability') == true;

Future<bool> desktopMessageAlertPermission() async =>
    await _foreground<bool>('permission') == true;

void publishDesktopMessageAlerts(
  AccountRecord? account,
  Map<String, Object> preferences,
) {
  if (!isDesktopMessageAlertTarget) return;
  final revision = ++_revision;
  final token = account?.token;
  final enabled = preferences['enabled'] != false;
  final rooms =
      Map<String, bool>.from(preferences['rooms'] as Map? ?? const {});
  final stopped = token == null || (!enabled && !rooms.containsValue(true));
  if (stopped) {
    unawaited(_foreground<bool>('disable'));
    return;
  }

  final expiry = token.expiresIn.millisecondsSinceEpoch;
  // Invoke the native fence immediately, before crossing any eligibility
  // check. The native generation must also fence late publication replies.
  unawaited(() async {
    if (await _foreground<bool>('pause') != true ||
        revision != _revision ||
        expiry <= DateTime.now().millisecondsSinceEpoch ||
        !await desktopMessageAlertCapability() ||
        !await desktopMessageAlertPermission() ||
        revision != _revision) {
      return;
    }
    final scope = await _foreground<String>('activate', {
      'uid': account!.uid,
      'epoch': account.notificationEpoch,
    });
    if (scope == null ||
        scope.isEmpty ||
        revision != _revision ||
        expiry <= DateTime.now().millisecondsSinceEpoch) {
      return;
    }
    await _foreground<bool>('publish', {
      'scope': scope,
      'uid': account.uid,
      'epoch': account.notificationEpoch,
      'person': account.userId,
      'access': token.accessToken,
      'expiry': expiry,
      'enabled': enabled,
      'rooms': rooms,
    });
  }());
}

Future<void> initializeDesktopMessageAlerts(
  void Function(NotificationTapPayload) onTap,
) async {
  Future<void> route(Object? raw) async {
    int? expiresAt;
    if (defaultTargetPlatform == TargetPlatform.linux &&
        raw is Map &&
        raw.containsKey('tap')) {
      final deadline = raw['expiresAt'];
      if (raw.length != 2 || deadline is! int || deadline <= 0) return;
      expiresAt = deadline;
      raw = raw['tap'];
    }
    if (raw is! Map ||
        raw.entries
            .any((entry) => entry.key is! String || entry.value is! String)) {
      return;
    }
    final tap = NotificationTapPayload.parse(Map<String, String>.from(raw),
        expiresAt: expiresAt);
    if (tap != null && await desktopMessageAlertCapability()) onTap(tap);
  }

  _ui.setMethodCallHandler((call) async {
    if (call.method == 'tap') await route(call.arguments);
  });
  if (await desktopMessageAlertCapability()) {
    await route(await _foreground<Object>('initialTap'));
  }
}

Future<void> rememberVisibleDesktopMessageAlert(String key,
    {int? createdAt}) async {
  if (!await desktopMessageAlertCapability() ||
      !await desktopMessageAlertPermission()) {
    return;
  }
  await _foreground<void>('rememberVisible', {
    'key': key,
    if (defaultTargetPlatform == TargetPlatform.linux &&
        createdAt != null &&
        createdAt > 0)
      'createdAt': createdAt,
  });
}

MessageAlertPost _decodePost(String? result) => switch (result) {
      'posted' => MessageAlertPost.posted,
      'handled' => MessageAlertPost.handled,
      _ => MessageAlertPost.rejected,
    };

Future<MessageAlertPost> postDesktopMessageAlert(
  String key,
  NotificationTapPayload tap, {
  required String body,
  required String title,
  int? createdAt,
}) async =>
    _decodePost(await _foreground<String>('post', {
      'key': key,
      'tap': tap.toMap(),
      'body': body,
      'title': title,
      if (defaultTargetPlatform == TargetPlatform.linux &&
          createdAt != null &&
          createdAt > 0)
        'createdAt': createdAt,
    }));

Future<void> runDesktopMessageAlertWorker({HttpClientAdapter? adapter}) async {
  WidgetsFlutterBinding.ensureInitialized();
  final authority = CancelToken();
  _worker.setMethodCallHandler((call) async {
    if (call.method == 'invalidate') authority.cancel();
  });
  final port = _DesktopPort();
  try {
    Duration remaining;
    try {
      remaining = Duration(
        milliseconds: await _worker.invokeMethod<int>('remaining') ?? 0,
      );
    } catch (_) {
      remaining = Duration.zero;
    }
    if (remaining <= Duration.zero || authority.isCancelled) {
      await port.finish(MessageAlertResult.stopped);
      return;
    }
    await runBackgroundMessageAlerts(
      port,
      authority: authority,
      timeLimit: remaining,
      scanBudget: remaining,
      adapter: adapter,
      activity: (result) => _worker.invokeMethod<void>('activity', result),
    );
  } finally {
    _worker.setMethodCallHandler(null);
  }
}

class _DesktopPort implements MessageAlertPort {
  @override
  Future<MessageAlertStart?> start() async {
    final value = await _worker.invokeMapMethod<String, Object?>('start');
    if (value == null) return null;
    return (
      scope: value['scope'] as String,
      since: value['since'] as int,
      cursor: value['cursor'] as String?,
      deferUntil: value['deferUntil'] as int,
      lastCompleted: value['lastCompleted'] as int? ?? 0,
    );
  }

  @override
  Future<MessageAlertLease?> readLease(MessageAlertStart start) async {
    final value = await _worker.invokeMapMethod<String, Object?>(
      'readLease',
      {'scope': start.scope},
    );
    if (value == null || value['scope'] != start.scope) return null;
    return (
      scope: start.scope,
      uid: value['uid'] as String,
      epoch: value['epoch'] as int,
      person: value['person'] as String,
      access: value['access'] as String,
      expiry: value['expiry'] as int,
      enabled: value['enabled'] as bool,
      rooms: Map<String, bool>.from(value['rooms'] as Map),
    );
  }

  @override
  Future<bool> valid() async =>
      await _worker.invokeMethod<bool>('valid') == true;

  @override
  Future<bool> checkpoint(
          {required int since, required String? cursor}) async =>
      await _worker.invokeMethod<bool>('checkpoint', {
        'since': since,
        'cursor': cursor,
      }) ==
      true;

  @override
  Future<void> defer(int until) =>
      _worker.invokeMethod<void>('defer', {'until': until});

  @override
  Future<MessageAlertPost> post(
          String key, NotificationTapPayload tap, String body,
          {String? title}) async =>
      _decodePost(await _worker.invokeMethod<String>('post', {
        'key': key,
        'tap': tap.toMap(),
        'body': body,
        if (title != null) 'title': title,
      }));

  @override
  Future<void> finish(MessageAlertResult result) async {
    try {
      await _worker.invokeMethod<void>('finish', {'result': result.name});
    } catch (_) {
      // The native hard deadline owns engine teardown.
    }
  }
}
