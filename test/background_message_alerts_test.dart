import 'dart:convert';

import 'package:dio/dio.dart';
import 'package:flutter/services.dart';
import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:webexlite/core/services/android_message_alerts_native.dart';
import 'package:webexlite/core/services/notification_tap_payload.dart';
import 'package:webexlite/init.dart' show messageAlertPolicy;

const _channel = MethodChannel('webexlite/message_alert_work');
const _leaseKey = 'webexlite.android.message-alert.access.v1';
const _accountUid = 'e23b32cc-347a-42d9-9c03-12626625a0eb';
const _roomUuid = '10d61f7a-ec24-4f03-80df-ab2a2eba558a';
const _messageUuid = 'ba3b090c-2ff8-4887-a2c9-a54c407e0001';

String _id(String kind, String uuid) =>
    base64.encode(utf8.encode('ciscospark://us/$kind/$uuid'));

class _SyntheticHttp implements HttpClientAdapter {
  _SyntheticHttp(this.respond);

  final ResponseBody Function(RequestOptions) respond;
  final requests = <RequestOptions>[];
  bool closed = false;

  @override
  Future<ResponseBody> fetch(
    RequestOptions options,
    Stream<Uint8List>? requestStream,
    Future<void>? cancelFuture,
  ) async {
    requests.add(options);
    return respond(options);
  }

  @override
  void close({bool force = false}) => closed = true;
}

ResponseBody _page(List<Map<String, Object>> rows, {String? next}) =>
    ResponseBody.fromString(jsonEncode({'items': rows}), 200, headers: {
      Headers.contentTypeHeader: [Headers.jsonContentType],
      if (next != null) 'link': ['<$next>; rel="next"'],
    });

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  final messenger =
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
  final room = _id('ROOM', _roomUuid);
  final own = _id('PEOPLE', '12345678-1234-1234-1234-123456789abc');
  late Map<String, Object?> lease;
  late Map<String, Object?>? start;
  late List<MethodCall> calls;
  late DateTime lower;

  Iterable<Object?> diagnostics() => calls
      .where((call) => call.method == 'diagnostic')
      .map((call) => call.arguments);

  void publish(String? raw) {
    FlutterSecureStorage.setMockInitialValues({
      if (raw != null) _leaseKey: raw,
    });
  }

  setUp(() {
    final now = DateTime.now().toUtc();
    lower = now.subtract(const Duration(minutes: 10));
    start = {
      'scope': 'synthetic/1',
      'since': lower.millisecondsSinceEpoch,
      'cursor': null,
      'defer': 0,
    };
    lease = {
      'scope': 'synthetic/1',
      'uid': _accountUid,
      'epoch': 2,
      'person': own,
      'access': 'synthetic-access',
      'expiry': now.add(const Duration(hours: 1)).millisecondsSinceEpoch,
      'preferences': {
        'enabled': false,
        'rooms': {room: true},
      },
    };
    calls = [];
    publish(jsonEncode(lease));
    messenger.setMockMethodCallHandler(_channel, (call) async {
      calls.add(call);
      return switch (call.method) {
        'start' => start,
        'checkpoint' || 'defer' || 'valid' => true,
        'post' => 'posted',
        'finish' || 'diagnostic' || 'activity' => null,
        _ => throw StateError('Unexpected worker call'),
      };
    });
  });

  tearDown(() {
    messenger.setMockMethodCallHandler(_channel, null);
    publish(null);
  });

  test(
      'Favorites use the generated Messages endpoint without discovering rooms',
      () async {
    start!['favorites'] = true;
    final muted = _id('ROOM', '9833aa52-e818-4a47-90d9-afcba058b319');
    lease['favoriteIds'] = [room, muted, room];
    publish(jsonEncode(lease));
    final http = _SyntheticHttp((request) {
      if (request.uri.pathSegments.length == 3) {
        return ResponseBody.fromString('{}', 403, headers: {
          Headers.contentTypeHeader: [Headers.jsonContentType],
        });
      }
      return _page([
        {
          'id': _id('MESSAGE', _messageUuid),
          'roomId': request.uri.queryParameters['roomId']!,
          'roomType': 'group',
          'personId': _id('PEOPLE', '12345678-1234-1234-1234-123456789abd'),
          'created': lower.add(const Duration(minutes: 1)).toIso8601String(),
        },
      ]);
    });
    await runMessageAlertWorker(adapter: http);
    expect(http.requests.map((r) => r.uri.pathSegments.take(2).join('/')),
        ['v1/messages', 'v1/rooms', 'v1/people', 'v1/messages']);
    expect(
        http.requests
            .where((r) => r.uri.path == '/v1/messages')
            .map((r) => r.uri.queryParameters['roomId']),
        [room, muted]);
    expect(calls.where((call) => call.method == 'post'), hasLength(1));
  });

  test('Favorites honor worker deferral and expired leases without API calls',
      () async {
    start!['favorites'] = true;
    lease['favoriteIds'] = [room];
    final http = _SyntheticHttp((_) => _page([]));
    start!['defer'] =
        DateTime.now().add(const Duration(minutes: 2)).millisecondsSinceEpoch;
    await runMessageAlertWorker(adapter: http);
    expect(http.requests, isEmpty);
    start!['defer'] = 0;
    lease['expiry'] = DateTime.now()
        .subtract(const Duration(seconds: 1))
        .millisecondsSinceEpoch;
    publish(jsonEncode(lease));
    await runMessageAlertWorker(adapter: http);
    expect(http.requests, isEmpty);
  });

  test('Favorites 429 stops the batch and retains a long server delay',
      () async {
    start!['favorites'] = true;
    lease['favoriteIds'] = [
      room,
      _id('ROOM', '9833aa52-e818-4a47-90d9-afcba058b319'),
    ];
    publish(jsonEncode(lease));
    final before = DateTime.now().millisecondsSinceEpoch;
    final http =
        _SyntheticHttp((_) => ResponseBody.fromString('{}', 429, headers: {
              Headers.contentTypeHeader: [Headers.jsonContentType],
              'retry-after': ['900000']
            }));
    await runMessageAlertWorker(adapter: http);
    expect(http.requests, hasLength(1));
    final deferred =
        calls.singleWhere((c) => c.method == 'defer').arguments as int;
    expect(deferred, greaterThanOrEqualTo(before + 900000000));
    expect(calls.where((call) => call.method == 'post'), isEmpty);
  });

  test('generated Rooms and Messages requests produce a stable routed alert',
      () async {
    final http = _SyntheticHttp((request) {
      if (request.uri.path == '/v1/rooms') {
        return _page([
          {'id': room, 'title': 'Synthetic room', 'type': 'group'},
        ]);
      }
      return _page([
        {
          'id': _id('MESSAGE', _messageUuid.toUpperCase()),
          'roomId': room,
          'roomType': 'group',
          'personId': _id('PEOPLE', '12345678-1234-1234-1234-123456789abd'),
          'created': lower.add(const Duration(minutes: 1)).toIso8601String(),
        },
      ]);
    });

    await runMessageAlertWorker(adapter: http);

    expect(
        http.requests
            .map((request) => request.uri.pathSegments.take(2).join('/')),
        ['v1/rooms', 'v1/messages', 'v1/people']);
    for (final request in http.requests) {
      expect(request.uri.origin, 'https://webexapis.com');
      expect(request.method, 'GET');
      expect(request.headers['Authorization'], 'Bearer synthetic-access');
      expect(request.followRedirects, isFalse);
      if (request.uri.pathSegments.length == 2) {
        expect(request.uri.queryParameters['max'], '50');
      }
    }
    final messageQuery = http.requests
        .firstWhere((r) => r.uri.path == '/v1/messages')
        .uri
        .queryParameters;
    expect(messageQuery['roomId'], room);
    final upper = DateTime.parse(messageQuery['before']!);
    final post = Map<String, String>.from(
      calls.singleWhere((call) => call.method == 'post').arguments as Map,
    );
    expect(post.remove('delivery'), '$_accountUid/2/$_roomUuid/$_messageUuid');
    expect(post.remove('body'), 'Someone • Message content unavailable');
    expect(post.remove('title'), 'Synthetic room');
    final tap = NotificationTapPayload.parse(post);
    expect(tap?.accountUid, _accountUid);
    expect(tap?.notificationEpoch, 2);
    expect(tap?.roomId, room);
    expect(calls.where((call) => call.method == 'checkpoint').last.arguments, {
      'since': upper.millisecondsSinceEpoch,
      'cursor': null,
    });
    expect(diagnostics(), [
      'api_start endpoint=rooms',
      matches(r'^api_result endpoint=rooms status=200 duration_ms=[0-9]+$'),
      'api_start endpoint=messages',
      matches(r'^api_result endpoint=messages status=200 duration_ms=[0-9]+$'),
      'scan=completed',
    ]);
    expect(calls.singleWhere((call) => call.method == 'activity').arguments,
        'complete:scan_complete');
    expect(calls.last.method, 'finish');
    expect(http.closed, isTrue);
  });

  test(
      'a blocked room overrides the worker policy without altering preferences',
      () async {
    final preferences = <String, Object>{
      'enabled': true,
      'rooms': <String, bool>{room: true, 'other-room': false},
    };
    lease['preferences'] = messageAlertPolicy(preferences, [room]);
    publish(jsonEncode(lease));
    final http = _SyntheticHttp((_) => _page([
          {'id': room, 'title': 'Synthetic room', 'type': 'group'},
        ]));

    await runMessageAlertWorker(adapter: http);

    expect(http.requests.map((request) => request.uri.path), ['/v1/rooms']);
    expect(calls.any((call) => call.method == 'post'), isFalse);
    expect(preferences['rooms'], {room: true, 'other-room': false});
    expect(messageAlertPolicy(preferences, const []), preferences);
  });

  test('a refused checkpoint after a request reports an incomplete scan',
      () async {
    var checkpoints = 0;
    final http = _SyntheticHttp((_) => _page([
          {'id': room, 'title': 'Synthetic room', 'type': 'group'},
        ]));
    messenger.setMockMethodCallHandler(_channel, (call) async {
      calls.add(call);
      return switch (call.method) {
        'start' => start,
        'valid' => true,
        'checkpoint' => ++checkpoints == 1,
        'diagnostic' || 'finish' => null,
        _ => throw StateError('Unexpected worker call'),
      };
    });

    await runMessageAlertWorker(adapter: http);

    expect(http.requests, hasLength(1));
    expect(diagnostics(), [
      'api_start endpoint=rooms',
      matches(r'^api_result endpoint=rooms status=200 duration_ms=[0-9]+$'),
      'scan=incomplete',
    ]);
  });

  test('transport failure records a category without the original error',
      () async {
    final http = _SyntheticHttp((options) => throw DioException(
          requestOptions: options,
          type: DioExceptionType.connectionTimeout,
          message: 'Private fixture error',
        ));

    await runMessageAlertWorker(adapter: http);

    expect(diagnostics(), [
      'api_start endpoint=rooms',
      matches(r'^api_result endpoint=rooms status=timeout duration_ms=[0-9]+$'),
    ]);
    expect(calls.last.arguments, isFalse);
  });

  test('off-origin continuation is rejected before a second request', () async {
    final http = _SyntheticHttp((_) => _page(
          [],
          next: 'https://example.invalid/v1/rooms?cursor=synthetic',
        ));

    await runMessageAlertWorker(adapter: http);

    expect(http.requests, hasLength(1));
    expect(calls.where((call) => call.method == 'post'), isEmpty);
    expect(calls.last.method, 'finish');
    final checkpoint = calls
        .singleWhere((call) => call.method == 'checkpoint')
        .arguments as Map;
    expect(checkpoint['since'], lower.millisecondsSinceEpoch);
    expect(checkpoint['cursor'], isNotNull);
    expect(http.closed, isTrue);
  });

  for (final status in [403, 503]) {
    test('HTTP $status preserves the watermark without a refresh', () async {
      final http = _SyntheticHttp((_) => ResponseBody.fromString(
            '{"message":"Synthetic response"}',
            status,
            headers: {
              Headers.contentTypeHeader: [Headers.jsonContentType],
              if (status == 503)
                'retry-after': ['Thu, 01 Jan 2099 00:00:00 GMT'],
            },
          ));

      await runMessageAlertWorker(adapter: http);

      expect(http.requests, hasLength(1));
      final checkpoint = calls
          .singleWhere((call) => call.method == 'checkpoint')
          .arguments as Map;
      expect(checkpoint['since'], lower.millisecondsSinceEpoch);
      expect(checkpoint['cursor'], isNotNull);
      expect(calls.where((call) => call.method == 'post'), isEmpty);
      final deferrals = calls.where((call) => call.method == 'defer');
      if (status == 503) {
        expect(deferrals.single.arguments,
            DateTime.utc(2099).millisecondsSinceEpoch);
      } else {
        expect(deferrals, isEmpty);
      }
      expect(
          diagnostics(),
          contains(matches(
            '^api_result endpoint=rooms status=$status duration_ms=[0-9]+\$',
          )));
      expect(calls.singleWhere((call) => call.method == 'activity').arguments,
          status == 503 ? 'retry:rate_limited' : 'skip:authorization_rejected');
      expect(calls.last.method, 'finish');
      expect(http.closed, isTrue);
    });
  }

  test('a request timeout records a terminal timeout and preserves retry',
      () async {
    final http = _SyntheticHttp((request) => throw DioException(
          requestOptions: request,
          type: DioExceptionType.receiveTimeout,
          message: 'synthetic-private-error',
        ));
    await runMessageAlertWorker(adapter: http);
    expect(calls.singleWhere((call) => call.method == 'activity').arguments,
        'timeout:request_timeout');
    expect(calls.last.method, 'finish');
    expect(calls.last.arguments, isFalse);
    expect(http.closed, isTrue);
  });

  for (final invalid in [
    'ineligible',
    'deferred',
    'cadence',
    'missing',
    'malformed',
    'foreign'
  ]) {
    test('$invalid run makes no requests or delivery writes', () async {
      switch (invalid) {
        case 'ineligible':
          start = null;
        case 'deferred':
          start!['defer'] = DateTime.utc(2099).millisecondsSinceEpoch;
        case 'cadence':
          start!['lastCompleted'] = DateTime.now().millisecondsSinceEpoch;
        case 'missing':
          publish(null);
        case 'malformed':
          publish('[');
        case 'foreign':
          publish(jsonEncode({...lease, 'scope': 'different/2'}));
      }
      final http = _SyntheticHttp((_) => _page([]));

      await runMessageAlertWorker(adapter: http);

      expect(http.requests, isEmpty);
      expect(
          calls
              .where((call) => call.method != 'diagnostic')
              .map((call) => call.method),
          ['start', 'activity', 'finish']);
      expect(
          calls.singleWhere((call) => call.method == 'activity').arguments,
          switch (invalid) {
            'ineligible' => 'skip:authority_unavailable',
            'deferred' => 'skip:server_defer',
            'cadence' => 'skip:poll_interval',
            'malformed' => 'failure:scan_failed',
            _ => 'skip:lease_unavailable',
          });
      expect(
          diagnostics().where((record) => record.toString().startsWith('api_')),
          isEmpty);
      if (invalid == 'cadence') {
        expect(diagnostics(), contains('skip=poll_interval'));
        expect(calls.last.arguments, isTrue);
      }
    });
  }

  test('a pending cursor resumes without waiting for the next cadence band',
      () async {
    final now = DateTime.now();
    start!['lastCompleted'] = now.millisecondsSinceEpoch;
    start!['cursor'] = jsonEncode({'upper': now.millisecondsSinceEpoch});
    final http = _SyntheticHttp((_) => _page([]));

    await runMessageAlertWorker(adapter: http);

    expect(http.requests, hasLength(1));
    expect(diagnostics(), contains('scan=completed'));
  });
}
