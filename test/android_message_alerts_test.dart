import 'dart:async';
import 'dart:convert';

import 'package:dio/dio.dart';
import 'package:flutter/services.dart';
import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:webexlite/core/services/android_message_alerts_native.dart';
import 'package:webexlite/core/services/webex_rest_transport.dart';

const channel = MethodChannel('webexlite/message_alert_work');
const uid = 'e23b32cc-347a-42d9-9c03-12626625a0eb';
const own = '12345678-1234-1234-1234-123456789abc';
const other = '12345678-1234-1234-1234-123456789abd';
String id(String kind, String value) =>
    base64.encode(utf8.encode('ciscospark://us/$kind/$value'));
final room = id('ROOM', '10d61f7a-ec24-4f03-80df-ab2a2eba558a');
final muted = id('ROOM', '20d61f7a-ec24-4f03-80df-ab2a2eba558a');
final now = DateTime.utc(2026, 1, 1, 12);
final prior = now.subtract(const Duration(minutes: 15)).millisecondsSinceEpoch;
final moreRooms = Uri.parse('https://webexapis.com/v1/rooms?cursor=2');
final moreMessages = Uri.parse('https://webexapis.com/v1/messages?cursor=2');

Map<String, dynamic> message(int index, String author, {int minutesAgo = 1}) {
  final suffix = index.toString().padLeft(4, '0');
  return {
    'id': id('MESSAGE', 'ba3b090c-2ff8-4887-a2c9-a54c407e$suffix'),
    'roomId': room,
    'personId': id('PEOPLE', author),
    'created': now.subtract(Duration(minutes: minutesAgo)).toIso8601String(),
  };
}

class FakeReader implements WebexSearchReader {
  bool fail = false;
  int burst = 0;

  @override
  Future<WebexSearchPage> searchPage(String resource, String query,
      {String? roomId,
      Uri? next,
      DateTime? before,
      required CancelToken cancelToken}) async {
    if (resource == 'rooms') {
      return next == null
          ? (rows: <Map<String, dynamic>>[], next: moreRooms)
          : (
              rows: [
                {'id': muted},
                {'id': room}
              ],
              next: null
            );
    }
    expect(roomId, room, reason: 'Muted room should be skipped');
    expect(before, now);
    if (burst > 0) {
      return (
        rows: List.generate(burst, (index) => message(index, other)),
        next: null,
      );
    }
    if (next == null) {
      return (rows: [message(1, own), message(2, other)], next: moreMessages);
    }
    if (fail) {
      throw DioException.connectionError(
          requestOptions: RequestOptions(path: '/messages'), reason: 'offline');
    }
    return (
      rows: [
        message(2, other),
        message(3, other),
        message(4, other, minutesAgo: 20)
      ],
      next: null
    );
  }
}

class FakeTransport implements HttpClientAdapter {
  FakeTransport(this.status);
  final int status;
  int requests = 0;

  @override
  Future<ResponseBody> fetch(RequestOptions options, Stream<Uint8List>? stream,
      Future<void>? cancelFuture) async {
    requests++;
    expect(options.uri.origin, 'https://webexapis.com');
    expect(options.headers['Authorization'], 'Bearer fake-access');
    return ResponseBody.fromString('{"items":[]}', status, headers: {
      Headers.contentTypeHeader: [Headers.jsonContentType],
      if (status == 429) 'retry-after': ['1200'],
    });
  }

  @override
  void close({bool force = false}) {}
}

class PendingTransport extends FakeTransport {
  PendingTransport() : super(200);
  final started = Completer<void>();
  final cancelled = Completer<void>();
  final response = Completer<ResponseBody>();

  @override
  Future<ResponseBody> fetch(RequestOptions options, Stream<Uint8List>? stream,
      Future<void>? cancelFuture) {
    expect(options.headers['Authorization'], 'Bearer fake-access');
    started.complete();
    unawaited(cancelFuture!.then((_) => cancelled.complete()));
    return response.future;
  }
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  final messenger =
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
  late Map<String, dynamic> start;
  late Set<String> sent;
  late Map lease;
  late bool fence;
  late bool fenceAfterPost;

  setUp(() {
    start = {'since': prior, 'cursor': null};
    sent = {};
    fence = true;
    fenceAfterPost = false;
    lease = {
      'expiry':
          DateTime.now().add(const Duration(hours: 1)).millisecondsSinceEpoch,
      'uid': uid,
      'epoch': 2,
      'person': id('PEOPLE', own),
      'preferences': {
        'enabled': true,
        'rooms': {muted: false}
      },
    };
    messenger.setMockMethodCallHandler(channel, (call) async {
      if (!fence) return call.method == 'post' ? null : false;
      if (call.method == 'valid') return true;
      if (call.method == 'checkpoint') {
        start = Map<String, dynamic>.from(call.arguments as Map);
        return true;
      }
      if (call.method == 'post') {
        final post = Map<String, String>.from(call.arguments as Map);
        expect(post['accountUid'], uid);
        expect(post['roomId'], room);
        final isNew = sent.add(post['delivery']!);
        if (fenceAfterPost) fence = false;
        return isNew ? 'posted' : 'seen';
      }
      throw StateError('Unexpected call');
    });
  });
  tearDown(() => messenger.setMockMethodCallHandler(channel, null));

  test('follows sparse pages, skips muted and own, and uses stable dedup keys',
      () async {
    await scanAndroidMessageAlerts(FakeReader(), lease, start, now);
    expect(sent, hasLength(2));
    expect(start['since'], now.millisecondsSinceEpoch);
    expect(start['cursor'], isNull);
  });

  test('network failure preserves the watermark and continuation', () async {
    final reader = FakeReader()..fail = true;
    await expectLater(scanAndroidMessageAlerts(reader, lease, start, now),
        throwsA(isA<DioException>()));
    expect(start['since'], prior);
    expect((jsonDecode(start['cursor'] as String) as Map)['messagePage'],
        moreMessages.toString());
    expect(sent, hasLength(1));
    reader.fail = false;
    await scanAndroidMessageAlerts(
        reader, lease, start, now.add(const Duration(minutes: 3)));
    expect(sent, hasLength(2));
    expect(start['since'], now.millisecondsSinceEpoch);
  });

  test('account fence prevents further posts and progress publication',
      () async {
    fenceAfterPost = true;
    await scanAndroidMessageAlerts(FakeReader(), lease, start, now);
    expect(sent, hasLength(1));
    expect(start['since'], prior);
    expect(start['cursor'], isNotNull);
  });

  test('limits alerts per tick without skipping the remainder of a page',
      () async {
    final reader = FakeReader()..burst = 13;
    await scanAndroidMessageAlerts(reader, lease, start, now);
    expect(sent, hasLength(12));
    expect(start['since'], prior);
    await scanAndroidMessageAlerts(reader, lease, start, now);
    expect(sent, hasLength(13));
    expect(start['since'], now.millisecondsSinceEpoch);
  });

  for (final status in [200, 401, 429, 500]) {
    test('worker maps HTTP $status to the expected cadence', () async {
      final expiry =
          DateTime.now().add(const Duration(hours: 1)).millisecondsSinceEpoch;
      FlutterSecureStorage.setMockInitialValues({
        'webexlite.android.message-alert.access.v1': jsonEncode({
          ...lease,
          'scope': 'scope',
          'access': 'fake-access',
          'expiry': expiry,
        }),
      });
      bool? successful;
      int? deferred;
      messenger.setMockMethodCallHandler(channel, (call) async {
        return switch (call.method) {
          'start' => {...start, 'scope': 'scope', 'defer': 0},
          'checkpoint' || 'valid' => true,
          'defer' => (deferred = call.arguments as int) > 0,
          'diagnostic' => null,
          'finish' => successful = call.arguments as bool,
          _ => throw StateError('Unexpected call'),
        };
      });
      final transport = FakeTransport(status);
      await runMessageAlertWorker(adapter: transport);
      expect(transport.requests, 1);
      expect(successful, status == 200 || status == 401);
      if (status == 429) {
        expect(deferred, greaterThan(DateTime.now().millisecondsSinceEpoch));
      } else {
        expect(deferred, isNull);
      }
    });
  }

  test('expired access lease stops before calling Webex', () async {
    FlutterSecureStorage.setMockInitialValues({
      'webexlite.android.message-alert.access.v1': jsonEncode({
        ...lease,
        'scope': 'scope',
        'access': 'fake-access',
        'expiry': 0,
      }),
    });
    bool? successful;
    messenger.setMockMethodCallHandler(channel, (call) async {
      if (call.method == 'start') {
        return {...start, 'scope': 'scope', 'defer': 0};
      }
      if (call.method == 'diagnostic') return null;
      if (call.method == 'finish') return successful = call.arguments as bool;
      throw StateError('Unexpected call');
    });
    final transport = FakeTransport(200);
    await runMessageAlertWorker(adapter: transport);
    expect(transport.requests, 0);
    expect(successful, isTrue);
  });
  test(
      'lease expires during an authorized request and discards a late response',
      () async {
    final expiry = DateTime.now().add(const Duration(milliseconds: 400));
    FlutterSecureStorage.setMockInitialValues({
      'webexlite.android.message-alert.access.v1': jsonEncode({
        ...lease,
        'scope': 'scope',
        'access': 'fake-access',
        'expiry': expiry.millisecondsSinceEpoch,
      }),
    });
    bool? successful;
    var checkpoints = 0;
    messenger.setMockMethodCallHandler(channel, (call) async {
      return switch (call.method) {
        'start' => {...start, 'scope': 'scope', 'defer': 0},
        'valid' => true,
        'checkpoint' => ++checkpoints == 1,
        'diagnostic' => null,
        'finish' => successful = call.arguments as bool,
        _ => throw StateError('Unexpected call after expiry'),
      };
    });
    final transport = PendingTransport();
    final job = runMessageAlertWorker(adapter: transport);
    await transport.started.future.timeout(const Duration(seconds: 2));
    await transport.cancelled.future.timeout(const Duration(seconds: 2));
    transport.response.complete(ResponseBody.fromString(
        jsonEncode({
          'items': [
            {'id': room}
          ]
        }),
        200,
        headers: {
          Headers.contentTypeHeader: [Headers.jsonContentType]
        }));
    await job;
    expect(checkpoints, 1);
    expect(successful, isTrue);
  });
  test('native scope revocation cancels a pending authorized request',
      () async {
    FlutterSecureStorage.setMockInitialValues({
      'webexlite.android.message-alert.access.v1': jsonEncode({
        ...lease,
        'scope': 'scope',
        'access': 'fake-access',
      }),
    });
    var checkpoints = 0;
    bool? successful;
    final diagnostics = <Object?>[];
    messenger.setMockMethodCallHandler(channel, (call) async {
      return switch (call.method) {
        'start' => {...start, 'scope': 'scope', 'defer': 0},
        'valid' => fence,
        'checkpoint' => ++checkpoints == 1,
        'diagnostic' => diagnostics.add(call.arguments),
        'finish' => successful = call.arguments as bool,
        _ => throw StateError('Unexpected call after scope revocation'),
      };
    });
    final transport = PendingTransport();
    final job = runMessageAlertWorker(adapter: transport);
    await transport.started.future.timeout(const Duration(seconds: 2));
    fence = false;
    await messenger.handlePlatformMessage(
        channel.name,
        const StandardMethodCodec()
            .encodeMethodCall(const MethodCall('invalidate')),
        (_) {});
    await transport.cancelled.future.timeout(const Duration(seconds: 2));
    transport.response.complete(ResponseBody.fromString('{"items":[]}', 200));
    await job;
    expect(
        diagnostics.where((record) => record.toString().startsWith('api_')), [
      'api_start endpoint=rooms',
      matches(
          r'^api_result endpoint=rooms status=cancelled duration_ms=[0-9]+$'),
    ]);
    expect(checkpoints, 1);
    expect(successful, isTrue);
  });
}
