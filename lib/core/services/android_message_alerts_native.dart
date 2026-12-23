import 'dart:async';
import 'dart:convert';

import 'package:dio/dio.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'package:flutter/widgets.dart';
import 'package:flutter_secure_storage/flutter_secure_storage.dart';

import '../accounts/account_model.dart';
import 'app_logging.dart';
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
    final report = call.arguments;
    if (call.method == 'notificationReport' && report is Map) {
      final event = report['event'];
      if (event == 'enable' ||
          event == 'settings_return' ||
          event == 'service' ||
          event == 'registration') {
        logAndroidNotification(event as String, report);
      }
    }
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
    await _channel
        .invokeMethod<bool>('pause', true)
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
    await _channel
        .invokeMethod<bool>(
          'prepareStartup',
          account == null
              ? null
              : '${account.uid}/${account.notificationEpoch}',
        )
        .timeout(const Duration(seconds: 2));
  } catch (_) {
    // The startup fence stays in place until the final publication.
  }
}

/// Only the foreground account owner publishes access authority. The worker
/// never opens Hive or receives a refresh token. A foreground refresh renews
/// this Android Keystore-protected lease.
Future<void> publishAndroidAlertAccount(
  AccountRecord? account,
  Map<String, Object> preferences, {
  List<String> favoriteIds = const [],
  int favoriteSeconds = 300,
  bool preferencesUnavailable = false,
  String? unavailableReason,
}) async {
  if (!_android) return;
  final revision = ++_revision;
  final token = account?.token;
  final stopped = token == null ||
      (preferences['enabled'] == false &&
          !(preferences['rooms'] as Map? ?? const {}).containsValue(true));
  void report(String reason) {
    if (revision == _revision) {
      logAndroidNotification(
          'schedule', {'job': reason, 'card': 'not_scheduled'});
    }
  }

  final fence = _channel
      .invokeMethod<bool>(stopped ? 'disable' : 'pause')
      .catchError((Object _) => false);
  _publications = _publications.then((_) async {
    final fenced = await fence;
    if (revision != _revision) return;
    if (fenced != true) {
      report(stopped ? 'authority_disable_failed' : 'authority_pause_failed');
      return;
    }
    if (stopped) {
      try {
        await _alertVault.delete(key: _leaseKey);
        report(unavailableReason ??
            (preferencesUnavailable
                ? 'preferences_unavailable'
                : token == null
                    ? 'account_unavailable'
                    : 'alerts_disabled'));
      } catch (_) {
        report('lease_clear_failed');
      }
      return;
    }
    String? scope;
    try {
      scope = await _channel.invokeMethod<String>(
        'activate',
        '${account!.uid}/${account.notificationEpoch}',
      );
    } catch (_) {
      report('authority_activate_failed');
      return;
    }
    if (revision != _revision) return;
    if (scope == null) {
      report('authority_activate_failed');
      return;
    }
    try {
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
          'favoriteIds': favoriteIds,
        }),
      );
    } catch (_) {
      report('lease_write_failed');
      return;
    }
    if (revision != _revision) return;
    try {
      final result =
          await _channel.invokeMapMethod<Object?, Object?>('schedule', {
        'scope': scope,
        'expiry': token.expiresIn.millisecondsSinceEpoch,
        'favoriteSeconds': favoriteIds.isEmpty ? 0 : favoriteSeconds,
      });
      if (revision != _revision) return;
      if (result == null) {
        report('schedule_bridge_failed');
      } else {
        logAndroidNotification('schedule', result);
      }
    } catch (_) {
      report('schedule_bridge_failed');
    }
  }).catchError((Object _) => report('schedule_bridge_failed'));
  await _publications;
}

Future<int> androidFavoritesBackoff(String account, {int? until}) async {
  if (!_android) return 0;
  try {
    return await _channel.invokeMethod<int>('favoritesBackoff', {
          'account': account,
          if (until != null) 'until': until,
        }) ??
        0;
  } catch (_) {
    return 0;
  }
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
  List<String>? favoriteRooms;

  @override
  Future<MessageAlertStart?> start() async {
    final value = await _channel.invokeMapMethod<String, dynamic>('start');
    if (value?['favorites'] == true) favoriteRooms = const [];
    return value == null ? null : _start(value);
  }

  @override
  Future<MessageAlertLease?> readLease(MessageAlertStart start) async {
    final raw = await _alertVault.read(key: _leaseKey);
    if (raw == null) return null;
    final value = jsonDecode(raw) as Map;
    if (value['scope'] != start.scope) return null;
    if (favoriteRooms != null) {
      favoriteRooms =
          List<String>.from(value['favoriteIds'] as List? ?? const []);
    }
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
  Future<MessageAlertPost> post(
      String key, NotificationTapPayload tap, String body,
      {String? title}) async {
    final result = await _channel.invokeMethod<String>('post', {
      ...tap.toMap(),
      'delivery': key,
      'body': body,
      if (title != null) 'title': title,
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
      favoriteRooms: () => port.favoriteRooms,
      activity: (result) => _channel.invokeMethod<void>('activity', result),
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
