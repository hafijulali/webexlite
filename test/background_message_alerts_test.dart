import 'dart:convert';

import 'package:dio/dio.dart';
import 'package:flutter/services.dart';
import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:webexlite/core/services/android_message_alerts_native.dart';
import 'package:webexlite/core/services/notification_tap_payload.dart';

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
        'finish' => null,
        _ => throw StateError('Unexpected worker call'),
      };
    });
  });

  tearDown(() {
    messenger.setMockMethodCallHandler(_channel, null);
    publish(null);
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

    expect(http.requests.map((request) => request.uri.path),
        ['/v1/rooms', '/v1/messages']);
    for (final request in http.requests) {
      expect(request.uri.origin, 'https://webexapis.com');
      expect(request.method, 'GET');
      expect(request.headers['Authorization'], 'Bearer synthetic-access');
      expect(request.followRedirects, isFalse);
      expect(request.uri.queryParameters['max'], '50');
    }
    final messageQuery = http.requests.last.uri.queryParameters;
    expect(messageQuery['roomId'], room);
    final upper = DateTime.parse(messageQuery['before']!);
    final post = Map<String, String>.from(
      calls.singleWhere((call) => call.method == 'post').arguments as Map,
    );
    expect(post.remove('delivery'), '$_accountUid/2/$_roomUuid/$_messageUuid');
    final tap = NotificationTapPayload.parse(post);
    expect(tap?.accountUid, _accountUid);
    expect(tap?.notificationEpoch, 2);
    expect(tap?.roomId, room);
    expect(calls.where((call) => call.method == 'checkpoint').last.arguments, {
      'since': upper.millisecondsSinceEpoch,
      'cursor': null,
    });
    expect(calls.last.method, 'finish');
    expect(http.closed, isTrue);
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
      expect(calls.last.method, 'finish');
      expect(http.closed, isTrue);
    });
  }

  for (final invalid in [
    'ineligible',
    'deferred',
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
      expect(calls.map((call) => call.method), ['start', 'finish']);
    });
  }
}
