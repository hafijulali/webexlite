import 'dart:async';
import 'dart:convert';
import 'dart:io' show HttpDate;

import 'package:dio/dio.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'package:flutter/widgets.dart';
import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:uuid/uuid.dart';

import '../accounts/account_model.dart';
import 'notification_tap_payload.dart';
import 'webex_rest_transport.dart';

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

Future<void> runMessageAlertWorker({HttpClientAdapter? adapter}) async {
  WidgetsFlutterBinding.ensureInitialized();
  var success = false;
  try {
    final start = await _channel.invokeMapMethod<String, dynamic>('start');
    final now = DateTime.now().toUtc();
    if (start == null || (start['defer'] as int) > now.millisecondsSinceEpoch) {
      success = true;
    } else {
      final raw = await _alertVault.read(key: _leaseKey);
      final lease = raw == null ? null : jsonDecode(raw) as Map;
      if (lease == null ||
          lease['scope'] != start['scope'] ||
          (lease['expiry'] as int) <= DateTime.now().millisecondsSinceEpoch) {
        success = true;
      } else {
        final dio = createWebexRestDio(adapter: adapter, logResponses: false);
        final api =
            createWebexBackgroundPageReader(dio, lease['access'] as String);
        try {
          await scanAndroidMessageAlerts(api, lease, start, now);
          success = true;
        } finally {
          dio.close(force: true);
        }
      }
    }
  } on DioException catch (error) {
    final status = error.response?.statusCode;
    success = status == 401 || status == 403;
    if (status == 429 || status == 503) {
      final hint = error.response?.headers.value('retry-after');
      final seconds = int.tryParse(hint ?? '');
      final now = DateTime.now().toUtc();
      final until = seconds != null
          ? now.add(Duration(seconds: seconds.clamp(0, 604800)))
          : _retryDate(hint) ?? now.add(const Duration(minutes: 15));
      await _channel.invokeMethod<bool>('defer', until.millisecondsSinceEpoch);
    }
  } catch (_) {
    // Keep the last verified checkpoint. Diagnostics must contain no payloads.
  } finally {
    await _channel.invokeMethod<void>('finish', success);
  }
}

DateTime? _retryDate(String? value) {
  if (value == null) return null;
  try {
    return HttpDate.parse(value);
  } on FormatException {
    return null;
  }
}

@visibleForTesting
Future<void> scanAndroidMessageAlerts(
  WebexSearchReader api,
  Map lease,
  Map start,
  DateTime now,
) async {
  final since = start['since'] as int;
  final saved = start['cursor'] as String?;
  final cursor = saved == null
      ? <String, dynamic>{'upper': now.millisecondsSinceEpoch}
      : Map<String, dynamic>.from(jsonDecode(saved) as Map);
  final upper = cursor['upper'] as int;
  if (upper < since) return;
  final before = DateTime.fromMillisecondsSinceEpoch(upper, isUtc: true);
  final preferences = lease['preferences'] as Map;
  final overrides = preferences['rooms'] as Map? ?? const {};
  final own = webexAlertResourceId(lease['person'], 'PEOPLE');
  if (own == null) throw const FormatException('Invalid account identity');
  final pages = <Uri>{};
  final budget = Stopwatch()..start();
  var posted = 0;
  final cancellation = CancelToken();
  final expiry = lease['expiry'] as int;
  bool fenced = false;
  void invalidate() {
    fenced = true;
    cancellation.cancel();
  }

  final lifetime = Timer(
    Duration(milliseconds: expiry - DateTime.now().millisecondsSinceEpoch),
    invalidate,
  );
  _channel.setMethodCallHandler((call) async {
    if (call.method == 'invalidate') invalidate();
  });
  final timeout = Timer(const Duration(seconds: 90), cancellation.cancel);

  Future<bool> valid() async {
    if (fenced ||
        DateTime.now().millisecondsSinceEpoch >= expiry ||
        await _channel.invokeMethod<bool>('valid') != true ||
        DateTime.now().millisecondsSinceEpoch >= expiry) {
      invalidate();
    }
    return !fenced;
  }

  Future<bool> checkpoint({bool complete = false}) async =>
      await valid() &&
      await _channel.invokeMethod<bool>('checkpoint', {
            'cursor': complete ? null : jsonEncode(cursor),
            'since': complete ? upper : since,
          }) ==
          true;

  try {
    for (var requests = 0;
        requests < 25 && budget.elapsed.inSeconds < 85;
        requests++) {
      if (!await checkpoint()) return;
      final rooms = cursor['rooms'] as List?;
      if (rooms == null) {
        if (!await valid()) return;
        final page = await api.searchPage(
          'rooms',
          '',
          next: _uri(cursor['roomPage']),
          cancelToken: cancellation,
        );
        if (!await valid()) return;
        if (page.next != null && !pages.add(page.next!)) {
          throw const FormatException('Repeated room page');
        }
        cursor['rooms'] =
            page.rows.map((room) => room['id'] as String).toList();
        cursor['roomPage'] = page.next?.toString();
        continue;
      }
      if (rooms.isEmpty) {
        if (cursor['roomPage'] == null) {
          await checkpoint(complete: true);
          return;
        }
        cursor.remove('rooms');
        continue;
      }
      final room = rooms.first as String;
      if (overrides[room] ?? (preferences['enabled'] != false)) {
        if (!await valid()) return;
        final page = await api.searchPage(
          'messages',
          '',
          roomId: room,
          next: _uri(cursor['messagePage']),
          before: before,
          cancelToken: cancellation,
        );
        if (!await valid()) return;
        if (page.next != null && !pages.add(page.next!)) {
          throw const FormatException('Repeated message page');
        }
        var reachedStart = false;
        for (final row in page.rows) {
          final created =
              DateTime.parse(row['created'] as String).millisecondsSinceEpoch;
          if (row['roomId'] != room) {
            throw const FormatException('Unexpected room');
          }
          if (created < since) {
            reachedStart = true;
            break;
          }
          if (created >= upper) continue;
          final sender = webexAlertResourceId(row['personId'], 'PEOPLE');
          if (sender == null) throw const FormatException('Invalid sender');
          if (sender == own) continue;
          final message = webexAlertResourceId(row['id'], 'MESSAGE');
          final roomKey = webexAlertResourceId(room, 'ROOM');
          if (message == null || roomKey == null) {
            throw const FormatException('Invalid message');
          }
          final tap = NotificationTapPayload(
            roomId: room,
            accountUid: lease['uid'] as String,
            notificationEpoch: lease['epoch'] as int,
            eventId: const Uuid().v4(),
          );
          if (!await valid()) return;
          final outcome = await _channel.invokeMethod<String>('post', {
            ...tap.toMap(),
            'delivery': '${lease['uid']}/${lease['epoch']}/$roomKey/$message',
          });
          if (outcome == null) return;
          if (outcome == 'posted' && ++posted >= 12) {
            // Keep this page pending. Its already posted IDs are deduplicated
            // on the next tick, so the page can finish without dropping rows.
            return;
          }
        }
        if (!reachedStart && page.next != null) {
          cursor['messagePage'] = page.next.toString();
          continue;
        }
      }
      rooms.removeAt(0);
      cursor.remove('messagePage');
    }
    await checkpoint();
  } on DioException {
    if (!fenced && await valid()) rethrow;
  } finally {
    lifetime.cancel();
    timeout.cancel();
    _channel.setMethodCallHandler(null);
  }
}

Uri? _uri(dynamic value) => value is String ? Uri.parse(value) : null;

String? webexAlertResourceId(Object? raw, String kind) {
  if (raw is! String || raw.length > 512) return null;
  try {
    final value = utf8.decode(base64.decode(base64.normalize(raw)));
    final match = RegExp(
      r'^ciscospark://[A-Za-z0-9_:-]+/([A-Z]+)/([0-9a-fA-F]{8}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{12})$',
    ).firstMatch(value);
    return match?.group(1) == kind ? match?.group(2)?.toLowerCase() : null;
  } on FormatException {
    return null;
  }
}

Future<void> rememberVisibleAndroidAlert(String key) async {
  if (!_android) return;
  try {
    await _channel.invokeMethod<void>('rememberVisible', key);
  } catch (_) {}
}
