import 'dart:async';
import 'dart:convert';
import 'dart:io' show HttpDate;

import 'package:dio/dio.dart';
import 'package:uuid/uuid.dart';

import '../accounts/account_model.dart' show validateAccountUid;
import 'notification_tap_payload.dart';
import 'webex_rest_transport.dart';

typedef MessageAlertStart = ({
  String scope,
  int since,
  String? cursor,
  int deferUntil,
});

typedef MessageAlertLease = ({
  String scope,
  String uid,
  int epoch,
  String person,
  String access,
  int expiry,
  bool enabled,
  Map<String, bool> rooms,
});

/// A handled key is retired by the platform ledger, including a key reserved
/// under an at-most-once delivery policy.
enum MessageAlertPost { posted, handled, rejected }

enum MessageAlertResult { completed, stopped, retry }

/// One adapter instance per invocation. Native operations must fence the
/// current run, account, permissions and expiry at the point of mutation.
abstract interface class MessageAlertPort {
  Future<MessageAlertStart?> start();
  Future<MessageAlertLease?> readLease(MessageAlertStart start);
  Future<bool> valid();
  Future<bool> checkpoint({required int since, required String? cursor});
  Future<MessageAlertPost> post(String key, NotificationTapPayload tap);
  Future<void> defer(int until);
  Future<void> finish(MessageAlertResult result);
}

Future<void> runBackgroundMessageAlerts(
  MessageAlertPort port, {
  required CancelToken authority,
  required Duration timeLimit,
  required Duration scanBudget,
  HttpClientAdapter? adapter,
  DateTime Function()? clock,
}) async {
  final now = clock ?? DateTime.now;
  var result = MessageAlertResult.stopped;
  MessageAlertLease? lease;
  bool live() =>
      !authority.isCancelled &&
      lease != null &&
      now().millisecondsSinceEpoch < lease.expiry;

  try {
    final start = await port.start();
    final upper = now().toUtc();
    if (start == null ||
        start.deferUntil > upper.millisecondsSinceEpoch ||
        authority.isCancelled) {
      return;
    }
    final published = await port.readLease(start);
    lease = published;
    if (published == null ||
        start.scope.isEmpty ||
        published.scope != start.scope ||
        published.epoch < 0 ||
        published.access.trim().isEmpty ||
        !live()) {
      return;
    }
    validateAccountUid(published.uid);
    if (webexAlertResourceId(published.person, 'PEOPLE') == null) return;

    final dio = createWebexRestDio(adapter: adapter, logResponses: false);
    try {
      await scanMessageAlerts(
        createWebexBackgroundPageReader(dio, published.access),
        published,
        start,
        upper,
        port: port,
        authority: authority,
        timeLimit: timeLimit,
        scanBudget: scanBudget,
        clock: now,
      );
      if (live()) result = MessageAlertResult.completed;
    } finally {
      dio.close(force: true);
    }
  } on DioException catch (error) {
    if (!live()) return;
    final status = error.response?.statusCode;
    if (status == 401 || status == 403) return;
    result = MessageAlertResult.retry;
    if (status == 429 || status == 503) {
      try {
        if (!await port.valid() || !live()) {
          result = MessageAlertResult.stopped;
          return;
        }
        final hint = error.response?.headers.value('retry-after');
        final seconds = int.tryParse(hint ?? '');
        final received = now().toUtc();
        final until = seconds != null
            ? received.add(Duration(seconds: seconds.clamp(0, 604800)))
            : _retryDate(hint) ?? received.add(const Duration(minutes: 15));
        await port.defer(until.millisecondsSinceEpoch);
        if (!live()) result = MessageAlertResult.stopped;
      } catch (_) {
        if (!live()) result = MessageAlertResult.stopped;
      }
    }
  } catch (_) {
    // Diagnostics must not contain bearer tokens or payloads.
    result = MessageAlertResult.retry;
  } finally {
    await port.finish(result);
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

Future<void> scanMessageAlerts(
  WebexSearchReader api,
  MessageAlertLease lease,
  MessageAlertStart start,
  DateTime now, {
  required MessageAlertPort port,
  required CancelToken authority,
  required Duration timeLimit,
  required Duration scanBudget,
  required DateTime Function() clock,
}) async {
  final since = start.since;
  final saved = start.cursor;
  final cursor = saved == null
      ? <String, dynamic>{'upper': now.millisecondsSinceEpoch}
      : Map<String, dynamic>.from(jsonDecode(saved) as Map);
  final upper = cursor['upper'] as int;
  if (upper < since) return;
  final before = DateTime.fromMillisecondsSinceEpoch(upper, isUtc: true);
  final own = webexAlertResourceId(lease.person, 'PEOPLE');
  if (own == null) throw const FormatException('Invalid account identity');
  final pages = <Uri>{};
  final budget = Stopwatch()..start();
  var posted = 0;
  final cancellation = CancelToken();
  final lifetime = Timer(
    Duration(milliseconds: lease.expiry - clock().millisecondsSinceEpoch),
    authority.cancel,
  );
  unawaited(authority.whenCancel.then((_) {
    if (!cancellation.isCancelled) cancellation.cancel();
  }));
  final timeout = Timer(timeLimit, cancellation.cancel);

  bool live() =>
      !authority.isCancelled && clock().millisecondsSinceEpoch < lease.expiry;

  Future<bool> valid() async {
    if (live() && await port.valid() && live()) {
      return !cancellation.isCancelled;
    }
    authority.cancel();
    return false;
  }

  Future<bool> checkpoint({bool complete = false}) async =>
      await valid() &&
      await port.checkpoint(
        since: complete ? upper : since,
        cursor: complete ? null : jsonEncode(cursor),
      );

  try {
    for (var requests = 0;
        requests < 25 && budget.elapsed < scanBudget;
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
      if (lease.rooms[room] ?? lease.enabled) {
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
            accountUid: lease.uid,
            notificationEpoch: lease.epoch,
            eventId: const Uuid().v4(),
          );
          if (!await valid()) return;
          final outcome = await port.post(
            '${lease.uid}/${lease.epoch}/$roomKey/$message',
            tap,
          );
          if (outcome == MessageAlertPost.rejected) return;
          if (outcome == MessageAlertPost.posted && ++posted >= 12) {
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
    if (live() && await port.valid() && live()) rethrow;
    authority.cancel();
  } finally {
    lifetime.cancel();
    timeout.cancel();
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
