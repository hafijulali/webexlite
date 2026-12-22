import 'dart:async';
import 'dart:convert';

import 'package:dio/dio.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'package:flutter/widgets.dart';
import 'package:flutter_secure_storage/flutter_secure_storage.dart';

import '../accounts/account_model.dart';
import 'background_message_alerts.dart';
import 'notification_tap_payload.dart';

import 'webex_rest_transport.dart';

export 'background_message_alerts.dart' show webexAlertResourceId;

const _channel = MethodChannel('webexlite/message_alert_work');
const _leaseKey = 'webexlite.android.message-alert.access.v1';
const _alertVault = FlutterSecureStorage(
  aOptions: AndroidOptions(
    storageNamespace: 'webexlite_message_alerts',
    resetOnError: false,
    migrateOnAlgorithmChange: false,
  ),
);
bool get _android => defaultTargetPlatform == TargetPlatform.android;
Future<void> _publications = Future.value();
int _revision = 0;

void initializeAndroidAlerts(void Function(Map<String, String?>) onTap) {
  if (!_android) return;
  void route(Object? raw) {
    if (raw is Map) onTap(Map<String, String?>.from(raw));
  }

  _channel.setMethodCallHandler((call) async {
    if (call.method == 'tap') route(call.arguments);
  });
  unawaited(
    _channel
        .invokeMethod<Object>('initialTap')
        .then(route)
        .catchError((Object _) {}),
  );
}

Future<void> suspendAndroidAlertStartup() async {
  ++_revision;
  try {
    await _channel.invokeMethod<bool>('pause', true)
        .timeout(const Duration(seconds: 2));
  } catch (_) {
    // Native activity startup already suspended the persisted scope.
  }
}

Future<void> clearAndroidDisplayedChat() async {
  try {
    await _channel.invokeMethod<void>('clearDisplayedChat');
  } on MissingPluginException {
    // Older runners still clear the plugin's chat channel.
  }
}

Future<void> prepareAndroidAlertStartup(AccountRecord? account) async {
  try {
    await _channel.invokeMethod<bool>(
      'prepareStartup',
      account == null ? null : '${account.uid}/${account.notificationEpoch}',
    ).timeout(const Duration(seconds: 2));
  } catch (_) {
    // The startup fence stays in place until the final publication.
  }
}

/// Only the foreground account owner publishes access authority. The worker
/// never opens Hive or receives a refresh token. A foreground refresh renews
/// this Android Keystore-protected lease.
void publishAndroidAlertAccount(
  AccountRecord? account,
  Map<String, Object> preferences,
) {
  if (!_android) return;
  final revision = ++_revision;
  final token = account?.token;
  final stopped = token == null ||
      (preferences['enabled'] == false &&
          !(preferences['rooms'] as Map? ?? const {}).containsValue(true));
  final fence = _channel
      .invokeMethod<bool>(stopped ? 'disable' : 'pause')
      .onError<PlatformException>((_, stack) => false)
      .onError<MissingPluginException>((_, stack) => false);
  _publications = _publications.then((_) async {
    if (await fence != true || revision != _revision) return;
    if (stopped) {
      await _alertVault.delete(key: _leaseKey);
      return;
    }
    final scope = await _channel.invokeMethod<String>(
      'activate',
      '${account!.uid}/${account.notificationEpoch}',
    );
    if (scope == null || revision != _revision) return;
    await _alertVault.write(
      key: _leaseKey,
      value: jsonEncode({
        'scope': scope,
        'uid': account.uid,
        'epoch': account.notificationEpoch,
        'person': account.userId,
        'access': token.accessToken,
        'expiry': token.expiresIn.millisecondsSinceEpoch,
        'preferences': preferences,
      }),
    );
    if (revision == _revision) {
      await _channel.invokeMethod<bool>('schedule', {
        'scope': scope,
        'expiry': token.expiresIn.millisecondsSinceEpoch,
      });
    }
  }).catchError((Object _) {
    // Optional delivery cannot affect sign-in, restore, or foreground alerts.
  });
}

/// Null on other platforms. Zero means an alert was already reserved.
Future<int?> reserveAndroidAlert(String key) async {
  if (!_android) return null;
  try {
    return await _channel.invokeMethod<int>('reserve', key) ?? -1;
  } catch (_) {
    return -1;
  }
}

const _timeLimit = Duration(seconds: 90);
const _scanBudget = Duration(seconds: 85);

class _AndroidMessageAlertPort implements MessageAlertPort {
  @override
  Future<MessageAlertStart?> start() async {
    final value = await _channel.invokeMapMethod<String, dynamic>('start');
    return value == null ? null : _start(value);
  }

  @override
  Future<MessageAlertLease?> readLease(MessageAlertStart start) async {
    final raw = await _alertVault.read(key: _leaseKey);
    if (raw == null) return null;
    final value = jsonDecode(raw) as Map;
    if (value['scope'] != start.scope) return null;
    return _lease(value);
  }

  @override
  Future<bool> valid() async =>
      await _channel.invokeMethod<bool>('valid') == true;

  @override
  Future<bool> checkpoint(
          {required int since, required String? cursor}) async =>
      await _channel.invokeMethod<bool>('checkpoint', {
        'since': since,
        'cursor': cursor,
      }) ==
      true;

  @override
  Future<MessageAlertPost> post(String key, NotificationTapPayload tap) async {
    final result = await _channel.invokeMethod<String>('post', {
      ...tap.toMap(),
      'delivery': key,
    });
    return switch (result) {
      'posted' => MessageAlertPost.posted,
      'seen' => MessageAlertPost.handled,
      _ => MessageAlertPost.rejected,
    };
  }

  @override
  Future<void> defer(int until) async {
    await _channel.invokeMethod<bool>('defer', until);
  }

  @override
  Future<void> finish(MessageAlertResult result) =>
      _channel.invokeMethod<void>('finish', result != MessageAlertResult.retry);
}

MessageAlertStart _start(Map value) => (
      scope: value['scope'] as String? ?? '',
      since: value['since'] as int,
      cursor: value['cursor'] as String?,
      deferUntil: value['defer'] as int? ?? 0,
      lastCompleted: value['lastCompleted'] as int? ?? 0,
    );

MessageAlertLease _lease(Map value) {
  final preferences = value['preferences'] as Map;
  return (
    scope: value['scope'] as String? ?? '',
    uid: value['uid'] as String,
    epoch: value['epoch'] as int,
    person: value['person'] as String,
    access: value['access'] as String? ?? '',
    expiry: value['expiry'] as int,
    enabled: preferences['enabled'] != false,
    rooms: Map<String, bool>.from(preferences['rooms'] as Map? ?? const {}),
  );
}

Future<void> _withAndroidRun(
  Future<void> Function(_AndroidMessageAlertPort, CancelToken) run,
) async {
  final authority = CancelToken();
  _channel.setMethodCallHandler((call) async {
    if (call.method == 'invalidate') authority.cancel();
  });
  try {
    await run(_AndroidMessageAlertPort(), authority);
  } finally {
    _channel.setMethodCallHandler(null);
  }
}

Future<void> runMessageAlertWorker({HttpClientAdapter? adapter}) async {
  WidgetsFlutterBinding.ensureInitialized();
  await _withAndroidRun(
    (port, authority) => runBackgroundMessageAlerts(
      port,
      authority: authority,
      timeLimit: _timeLimit,
      scanBudget: _scanBudget,
      adapter: adapter,
      diagnostic: (record) => unawaited(
        _channel
            .invokeMethod<void>('diagnostic', record)
            .catchError((Object _) {}),
      ),
    ),
  );
}

@visibleForTesting
Future<void> scanAndroidMessageAlerts(
  WebexSearchReader api,
  Map lease,
  Map start,
  DateTime now,
) =>
    _withAndroidRun(
      (port, authority) async {
        await scanMessageAlerts(
          api,
          _lease(lease),
          _start(start),
          now,
          port: port,
          authority: authority,
          timeLimit: _timeLimit,
          scanBudget: _scanBudget,
          clock: DateTime.now,
        );
      },
    );

Future<void> rememberVisibleAndroidAlert(String key) async {
  if (!_android) return;
  try {
    await _channel.invokeMethod<void>('rememberVisible', key);
  } catch (_) {}
}
