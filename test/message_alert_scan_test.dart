import 'dart:convert';

import 'package:dio/dio.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:webexlite/core/services/background_message_alerts.dart';
import 'package:webexlite/core/services/notification_tap_payload.dart';
import 'package:webexlite/core/services/webex_rest_transport.dart';

final _now = DateTime.utc(2026, 1, 1);
const _uid = 'e23b32cc-347a-42d9-9c03-12626625a0eb';
String _id(String kind, String uuid) =>
    base64.encode(utf8.encode('ciscospark://us/$kind/$uuid'));
final _room = _id('ROOM', '10000000-0000-0000-0000-000000000001');
final _own = _id('PEOPLE', '20000000-0000-0000-0000-000000000001');
final _other = _id('PEOPLE', '20000000-0000-0000-0000-000000000002');

class _Reader implements WebexSearchReader {
  void Function(CancelToken)? onMessageResponse;

  @override
  Future<WebexSearchPage> searchPage(
    String resource,
    String query, {
    String? roomId,
    Uri? next,
    DateTime? before,
    required CancelToken cancelToken,
  }) async {
    if (resource == 'rooms') {
      return (
        rows: [
          {'id': _room}
        ],
        next: null
      );
    }
    expect(before, _now);
    onMessageResponse?.call(cancelToken);
    return (
      rows: [
        for (final id in ['1', '2'])
          {
            'id': _id('MESSAGE', '30000000-0000-0000-0000-00000000000$id'),
            'roomId': _room,
            'personId': _other,
            'created':
                _now.subtract(const Duration(minutes: 1)).toIso8601String(),
          },
      ],
      next: null,
    );
  }
}

class _Port implements MessageAlertPort {
  DateTime now = _now;
  final authority = CancelToken();
  final ledger = <String>{};
  int submissions = 0;
  bool current = true;
  bool loseFirstPost = false;
  void Function()? onPost;
  var state = (
    scope: 'generation',
    since: _now.subtract(const Duration(minutes: 5)).millisecondsSinceEpoch,
    cursor: null as String?,
    deferUntil: 0,
    lastCompleted: 0,
  );

  @override
  Future<MessageAlertStart?> start() async => state;

  @override
  Future<MessageAlertLease?> readLease(MessageAlertStart start) async => (
        scope: start.scope,
        uid: _uid,
        epoch: 2,
        person: _own,
        access: 'synthetic',
        expiry: _now.add(const Duration(minutes: 1)).millisecondsSinceEpoch,
        enabled: true,
        rooms: <String, bool>{},
      );

  @override
  Future<bool> valid() async => current;

  @override
  Future<bool> checkpoint({required int since, required String? cursor}) async {
    if (!current) return false;
    state = (
      scope: state.scope,
      since: since,
      cursor: cursor,
      deferUntil: 0,
      lastCompleted: state.lastCompleted,
    );
    return true;
  }

  @override
  Future<MessageAlertPost> post(
      String key, NotificationTapPayload tap, String body,
      {String? title}) async {
    if (!ledger.add(key)) return MessageAlertPost.handled;
    if (loseFirstPost) {
      loseFirstPost = false;
      return MessageAlertPost.rejected;
    }
    submissions++;
    onPost?.call();
    return MessageAlertPost.posted;
  }

  @override
  Future<void> defer(int until) async => throw StateError('Unexpected defer');

  @override
  Future<void> finish(MessageAlertResult result) async {}

  Future<bool> scan(_Reader reader) async => scanMessageAlerts(
        reader,
        (await readLease(state))!,
        state,
        now,
        port: this,
        authority: authority,
        timeLimit: const Duration(seconds: 90),
        scanBudget: const Duration(seconds: 85),
        clock: () => now,
      );
}

void main() {
  test('expiry while a message request is outstanding fences its response',
      () async {
    final port = _Port();
    final since = port.state.since;
    final reader = _Reader()
      ..onMessageResponse = (_) {
        port.now = _now.add(const Duration(minutes: 1));
      };

    await port.scan(reader);

    expect(port.submissions, 0);
    expect(port.state.since, since);
    expect(port.state.cursor, isNotNull);
  });

  test('authority cancellation reaches HTTP even if its response still arrives',
      () async {
    final port = _Port();
    final since = port.state.since;
    CancelToken? request;
    final reader = _Reader()
      ..onMessageResponse = (token) {
        request = token;
        port.authority.cancel();
      };

    await port.scan(reader);

    expect(request?.isCancelled, isTrue);
    expect(port.submissions, 0);
    expect(port.state.since, since);
  });

  for (final expired in [true, false]) {
    test(
        '${expired ? 'expiry' : 'generation change'} between posts fences the page',
        () async {
      final port = _Port();
      final since = port.state.since;
      port.onPost = () {
        if (expired) {
          port.now = _now.add(const Duration(minutes: 1));
        } else {
          port.current = false;
        }
      };

      await port.scan(_Reader());

      expect(port.submissions, 1);
      expect(port.state.since, since);
      expect(port.state.cursor, isNotNull);
    });
  }

  test('at-most-once reservation loss resumes without replaying the key',
      () async {
    final port = _Port()..loseFirstPost = true;
    final since = port.state.since;

    await port.scan(_Reader());
    expect(port.ledger, hasLength(1));
    expect(port.submissions, 0);
    expect(port.state.since, since);

    port.now = _now.add(const Duration(seconds: 10));
    await port.scan(_Reader());
    expect(port.ledger, hasLength(2));
    expect(port.submissions, 1);
    expect(port.state.since, _now.millisecondsSinceEpoch);
    expect(port.state.cursor, isNull);
  });
}
