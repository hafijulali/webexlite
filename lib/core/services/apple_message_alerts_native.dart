import 'dart:async';

import 'package:dio/dio.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'package:flutter/widgets.dart';

import '../accounts/account_model.dart';
import 'background_message_alerts.dart';
import 'notification_tap_payload.dart';

const _ui = MethodChannel('webexlite/apple_message_alert_ui_v1');
const _worker = MethodChannel('webexlite/apple_message_alert_run_v1');
bool get _ios => !kIsWeb && defaultTargetPlatform == TargetPlatform.iOS;

void publishAppleMessageAlerts(
  AccountRecord? account,
  Map<String, Object> preferences,
) {
  if (!_ios) return;
  final token = account?.token;
  unawaited(_ui
      .invokeMethod<void>(
          'publish',
          token == null
              ? null
              : {
                  'uid': account!.uid,
                  'epoch': account.notificationEpoch,
                  'person': account.userId,
                  'access': token.accessToken,
                  'expiry': token.expiresIn.millisecondsSinceEpoch,
                  'enabled': preferences['enabled'] != false,
                  'rooms': preferences['rooms'] ?? const <String, bool>{},
                })
      .catchError((Object _) {}));
}

Future<int?> reserveAppleMessageAlert(String key) async {
  if (!_ios) return null;
  try {
    return await _ui.invokeMethod<int>('reserve', key);
  } on MissingPluginException {
    return null;
  } on PlatformException {
    return -1;
  }
}

Future<void> rememberVisibleAppleMessageAlert(String key) async {
  if (!_ios) return;
  try {
    await _ui.invokeMethod<void>('rememberVisible', key);
  } catch (_) {
    // Foreground notification handling remains available without the adapter.
  }
}

Future<void> runAppleMessageAlertWorker({HttpClientAdapter? adapter}) async {
  WidgetsFlutterBinding.ensureInitialized();
  final authority = CancelToken();
  _worker.setMethodCallHandler((call) async {
    if (call.method == 'cancel') authority.cancel();
  });
  try {
    final remaining = Duration(
      milliseconds: await _worker.invokeMethod<int>('remaining') ?? 0,
    );
    if (remaining <= Duration.zero) {
      await _worker.invokeMethod<void>('finish', 'stopped');
      return;
    }
    await runBackgroundMessageAlerts(
      _ApplePort(authority),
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

class _ApplePort implements MessageAlertPort {
  _ApplePort(this.authority);

  final CancelToken authority;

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
      start.scope,
    );
    if (value == null) return null;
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
  Future<bool> valid() async {
    final valid = await _worker.invokeMethod<bool>('valid') == true;
    if (!valid) authority.cancel();
    return valid;
  }

  @override
  Future<bool> checkpoint(
          {required int since, required String? cursor}) async =>
      await _worker.invokeMethod<bool>('checkpoint', {
        'since': since,
        'cursor': cursor,
      }) ==
      true;

  @override
  Future<void> defer(int until) => _worker.invokeMethod<void>('defer', until);

  @override
  Future<MessageAlertPost> post(
      String key, NotificationTapPayload tap, String body,
      {String? title}) async {
    final result = await _worker.invokeMethod<String>('post', {
      'key': key,
      'tap': tap.toMap(),
      'body': body,
      if (title != null) 'title': title,
    });
    return switch (result) {
      'posted' => MessageAlertPost.posted,
      'handled' => MessageAlertPost.handled,
      _ => MessageAlertPost.rejected,
    };
  }

  @override
  Future<void> finish(MessageAlertResult result) =>
      _worker.invokeMethod<void>('finish', result.name);
}
