import 'dart:async';
import 'dart:convert';
import 'dart:typed_data';

import 'package:dio/dio.dart';
import 'package:uuid/uuid.dart';

import '../accounts/account_model.dart' show validateAccountUid;
import 'message_notification_preview.dart';
import 'notification_tap_payload.dart';
import 'important_updates_interval.dart';
import 'polling_strategy.dart';
import 'webex_rest_transport.dart';

typedef MessageAlertStart = ({
  String scope,
  int since,
  String? cursor,
  int deferUntil,
  int lastCompleted,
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
  Future<MessageAlertPost> post(
      String key, NotificationTapPayload tap, String body,
      {String? title});
  Future<void> defer(int until);
  Future<void> finish(MessageAlertResult result);
}

Future<void> runBackgroundMessageAlerts(
  MessageAlertPort port, {
  required CancelToken authority,
  required Duration timeLimit,
  required Duration scanBudget,
  HttpClientAdapter? adapter,
  void Function(String)? diagnostic,
  Future<void> Function(String)? activity,
  DateTime Function()? clock,
  List<String>? Function()? favoriteRooms,
}) async {
  final now = clock ?? DateTime.now;
  final cadence = PollingStrategy(PollingStrategy.defaultRanges, clock: now);
  var result = MessageAlertResult.stopped;
  var activityResult = 'skip:authority_unavailable';
  var scanTimedOut = false;
  MessageAlertLease? lease;
  bool live() =>
      !authority.isCancelled &&
      lease != null &&
      now().millisecondsSinceEpoch < lease.expiry;

  try {
    final start = await port.start();
    final upper = now().toUtc();
    if (start == null || authority.isCancelled) {
      diagnostic?.call('skip=authority_unavailable');
      return;
    }
    if (start.deferUntil > upper.millisecondsSinceEpoch) {
      activityResult = 'skip:server_defer';
      diagnostic?.call('skip=server_defer');
      return;
    }
    if (favoriteRooms?.call() == null &&
        !cadence.isDue(
            lastCompleted: start.lastCompleted > 0
                ? DateTime.fromMillisecondsSinceEpoch(start.lastCompleted,
                    isUtc: true)
                : null,
            hasContinuation: start.cursor != null)) {
      activityResult = 'skip:poll_interval';
      diagnostic?.call('skip=poll_interval');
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
      activityResult = 'skip:lease_unavailable';
      diagnostic?.call('skip=lease_unavailable');
      return;
    }
    validateAccountUid(published.uid);
    if (webexAlertResourceId(published.person, 'PEOPLE') == null) {
      activityResult = 'skip:invalid_identity';
      diagnostic?.call('skip=invalid_identity');
      return;
    }

    final dio = createWebexRestDio(adapter: adapter, logDiagnostics: false);
    if (diagnostic != null) {
      dio.httpClientAdapter = _BackgroundRequestDiagnostics(
        dio.httpClientAdapter,
        diagnostic,
      );
    }
    try {
      final complete = await scanMessageAlerts(
        createWebexBackgroundPageReader(dio, published.access),
        published,
        start,
        upper,
        port: port,
        authority: authority,
        timeLimit: timeLimit,
        scanBudget: scanBudget,
        clock: now,
        onTimeout: () => scanTimedOut = true,
        favoriteRooms: favoriteRooms?.call(),
      );
      diagnostic?.call(complete ? 'scan=completed' : 'scan=incomplete');
      if (live()) {
        result = MessageAlertResult.completed;
        activityResult = scanTimedOut
            ? 'timeout:scan_timeout'
            : complete
                ? 'complete:scan_complete'
                : 'complete:continuation';
      }
    } finally {
      dio.close(force: true);
    }
  } on DioException catch (error) {
    if (!live()) return;
    final status = error.response?.statusCode;
    if (status == 401 || status == 403) {
      activityResult = 'skip:authorization_rejected';
      diagnostic?.call('scan=authorization_rejected');
      return;
    }
    result = MessageAlertResult.retry;
    activityResult = switch (error.type) {
      _ when scanTimedOut => 'timeout:scan_timeout',
      DioExceptionType.connectionTimeout ||
      DioExceptionType.sendTimeout ||
      DioExceptionType.receiveTimeout =>
        'timeout:request_timeout',
      _ when status == 429 || status == 503 => 'retry:rate_limited',
      _ => 'retry:transport',
    };
    if (status == 429 || status == 503) {
      try {
        if (!await port.valid() || !live()) {
          result = MessageAlertResult.stopped;
          activityResult = 'skip:authority_unavailable';
          return;
        }
        final hint = error.response?.headers.value('retry-after');
        final until = webexRetryDeadline(hint, now().toUtc());
        await port.defer(until.millisecondsSinceEpoch);
        if (!live()) result = MessageAlertResult.stopped;
      } catch (_) {
        if (!live()) result = MessageAlertResult.stopped;
      }
    }
  } catch (_) {
    result = MessageAlertResult.retry;
    activityResult = 'failure:scan_failed';
  } finally {
    try {
      await activity?.call(activityResult);
    } catch (_) {
      // The optional activity journal cannot prevent the scheduler reply.
    }
    await port.finish(result);
  }
}

Future<bool> scanMessageAlerts(
  WebexSearchReader api,
  MessageAlertLease lease,
  MessageAlertStart start,
  DateTime now, {
  required MessageAlertPort port,
  required CancelToken authority,
  required Duration timeLimit,
  required Duration scanBudget,
  required DateTime Function() clock,
  void Function()? onTimeout,
  List<String>? favoriteRooms,
}) async {
  final since = start.since;
  final saved = start.cursor;
  final cursor = saved == null
      ? <String, dynamic>{'upper': now.millisecondsSinceEpoch}
      : Map<String, dynamic>.from(jsonDecode(saved) as Map);
  if (favoriteRooms != null) {
    final ids = favoriteRooms.toSet();
    final remaining = cursor['rooms'];
    cursor['rooms'] = remaining is List
        ? remaining.whereType<String>().where(ids.contains).toList()
        : ids.toList();
    if ((cursor['rooms'] as List).firstOrNull !=
        (remaining is List ? remaining.firstOrNull : null)) {
      cursor.remove('messagePage');
    }
  }
  final upper = cursor['upper'] as int;
  if (upper < since) return false;
  final before = DateTime.fromMillisecondsSinceEpoch(upper, isUtc: true);
  final own = webexAlertResourceId(lease.person, 'PEOPLE');
  if (own == null) throw const FormatException('Invalid account identity');
  final pages = <Uri>{};
  final budget = Stopwatch()..start();
  var posted = 0;
  final roomTitles = <String, String?>{};
  final senderNames = <String, String?>{};
  final labels = api is WebexNotificationLabelReader
      ? api as WebexNotificationLabelReader
      : null;
  final cancellation = CancelToken();
  final lifetime = Timer(
    Duration(milliseconds: lease.expiry - clock().millisecondsSinceEpoch),
    authority.cancel,
  );
  unawaited(authority.whenCancel.then((_) {
    if (!cancellation.isCancelled) cancellation.cancel();
  }));
  final timeout = Timer(timeLimit, () {
    onTimeout?.call();
    cancellation.cancel();
  });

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

  Future<String?> readLabel(Future<String?> Function() read) async {
    if (budget.elapsed >= scanBudget) return null;
    try {
      return await read().timeout(const Duration(milliseconds: 750));
    } on DioException catch (error) {
      final status = error.response?.statusCode;
      if (status == 429 || status == 503) rethrow;
      return null;
    } catch (_) {
      return null;
    }
  }

  try {
    for (var requests = 0;
        requests < 25 && budget.elapsed < scanBudget;
        requests++) {
      if (!await checkpoint()) return false;
      final rooms = cursor['rooms'] as List?;
      if (rooms == null) {
        if (!await valid()) return false;
        final page = await api.searchPage(
          'rooms',
          '',
          next: _uri(cursor['roomPage']),
          cancelToken: cancellation,
        );
        if (!await valid()) return false;
        if (page.next != null && !pages.add(page.next!)) {
          throw const FormatException('Repeated room page');
        }
        for (final room in page.rows) {
          roomTitles[room['id'] as String] =
              notificationLabel(room['title'], limit: 120);
        }
        cursor['rooms'] =
            page.rows.map((room) => room['id'] as String).toList();
        cursor['roomPage'] = page.next?.toString();
        continue;
      }
      if (rooms.isEmpty) {
        if (cursor['roomPage'] == null) {
          return await checkpoint(complete: true);
        }
        cursor.remove('rooms');
        continue;
      }
      final room = rooms.first as String;
      final mayNotify = lease.rooms[room] ?? lease.enabled;
      if (favoriteRooms != null || mayNotify) {
        if (!await valid()) return false;
        final WebexSearchPage page;
        try {
          page = await api.searchPage(
            'messages',
            '',
            roomId: room,
            next: _uri(cursor['messagePage']),
            before: before,
            cancelToken: cancellation,
          );
        } on DioException catch (error) {
          final status = error.response?.statusCode;
          if (favoriteRooms == null || (status != 403 && status != 404)) {
            rethrow;
          }
          if (!await valid()) return false;
          rooms.removeAt(0);
          cursor.remove('messagePage');
          continue;
        }
        if (!await valid()) return false;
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
          if (created >= upper || !mayNotify) continue;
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
          if (!await valid()) return false;
          final senderId = row['personId'] as String;
          if (labels != null &&
              roomTitles[room] == null &&
              !roomTitles.containsKey(room)) {
            roomTitles[room] = await readLabel(
                () => labels.notificationRoom(room, cancelToken: cancellation));
          }
          if (labels != null && !senderNames.containsKey(senderId)) {
            senderNames[senderId] = await readLabel(() =>
                labels.notificationSender(senderId, cancelToken: cancellation));
          }
          if (!await valid()) return false;
          final outcome = await port.post(
            '${lease.uid}/${lease.epoch}/$roomKey/$message',
            tap,
            notificationMessageLine(row, senderNames[senderId]),
            title: notificationRoomTitle(roomTitles[room]),
          );
          if (outcome == MessageAlertPost.rejected) return false;
          if (outcome == MessageAlertPost.posted && ++posted >= 12) {
            // Keep this page pending. Its already posted IDs are deduplicated
            // on the next tick, so the page can finish without dropping rows.
            return false;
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
  return false;
}

class _BackgroundRequestDiagnostics implements HttpClientAdapter {
  _BackgroundRequestDiagnostics(this._delegate, this._log);

  final HttpClientAdapter _delegate;
  final void Function(String) _log;

  @override
  Future<ResponseBody> fetch(
    RequestOptions options,
    Stream<Uint8List>? requestStream,
    Future<void>? cancelFuture,
  ) async {
    final endpoint = switch (options.uri.path) {
      '/v1/rooms' => 'rooms',
      '/v1/messages' => 'messages',
      _ => null,
    };
    if (endpoint == null || options.method != 'GET') {
      return _delegate.fetch(options, requestStream, cancelFuture);
    }

    _log('api_start endpoint=$endpoint');
    final elapsed = Stopwatch()..start();
    var status = 'transport_error';
    var recorded = false;
    void result(String outcome) {
      if (recorded) return;
      recorded = true;
      _log('api_result endpoint=$endpoint status=$outcome '
          'duration_ms=${elapsed.elapsedMilliseconds}');
    }

    if (cancelFuture != null) {
      unawaited(cancelFuture.then((_) => result('cancelled')));
    }
    try {
      final response =
          await _delegate.fetch(options, requestStream, cancelFuture);
      status = response.statusCode.toString();
      return response;
    } on DioException catch (error) {
      status = error.response?.statusCode?.toString() ??
          switch (error.type) {
            DioExceptionType.cancel => 'cancelled',
            DioExceptionType.connectionTimeout ||
            DioExceptionType.sendTimeout ||
            DioExceptionType.receiveTimeout =>
              'timeout',
            _ => 'transport_error',
          };
      rethrow;
    } finally {
      result(status);
    }
  }

  @override
  void close({bool force = false}) => _delegate.close(force: force);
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
