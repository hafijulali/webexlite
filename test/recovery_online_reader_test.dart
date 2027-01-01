import 'dart:convert';
import 'dart:typed_data';

import 'package:dio/dio.dart';
import 'package:webexlite/core/theme/material_compat.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:webexlite/core/services/recovery_online_reader.dart';
import 'package:webexlite/screens/recovery_page/recovery_online_page.dart';

class _Adapter implements HttpClientAdapter {
  final urls = <Uri>[];
  final methods = <String>[];
  bool closed = false;

  @override
  void close({bool force = false}) {
    closed = true;
  }

  @override
  Future<ResponseBody> fetch(RequestOptions options,
      Stream<Uint8List>? requestStream, Future<void>? cancelFuture) async {
    expect(options.headers['Authorization'], 'Bearer synthetic');
    urls.add(options.uri);
    methods.add(options.method);
    final spaces = options.uri.path == '/v1/rooms';
    final item = spaces
        ? {'id': 'one', 'title': 'Synthetic space'}
        : {'id': 'two', 'text': 'Synthetic message', 'roomId': 'one'};
    final headers = {
      Headers.contentTypeHeader: ['application/json']
    };
    if (spaces && options.uri.queryParameters['page'] == null) {
      headers['link'] = [
        '<https://webexapis.com/v1/rooms?page=second&max=200>; rel="next"'
      ];
    }
    return ResponseBody.fromString(
        jsonEncode({
          'items': [item]
        }),
        200,
        headers: headers);
  }
}

class _Reader implements RecoveryOnlineReader {
  bool closed = false;
  @override
  Future<RecoveryOnlineResult> spaces(Uri? next) async =>
      (rows: [(id: 'one', text: 'Synthetic space')], next: null);
  @override
  Future<RecoveryOnlineResult> messages(String roomId, Uri? next) async =>
      (rows: [(id: 'two', text: 'Synthetic message')], next: null);
  @override
  void close() {
    closed = true;
  }
}

void main() {
  test('generated client uses bounded GET pages and rejects foreign links',
      () async {
    final adapter = _Adapter();
    final online = WebexRecoveryOnlineReader('synthetic', adapter: adapter);
    final page = await online.spaces(null);
    expect(page.rows.single.text, 'Synthetic space');
    await online.spaces(page.next);
    await online.messages('one', null);
    expect(adapter.methods, ['GET', 'GET', 'GET']);
    expect(adapter.urls.map((uri) => uri.queryParameters['max']),
        everyElement('20'));
    expect(adapter.urls[1].queryParameters['page'], 'second');
    expect(adapter.urls[2].queryParameters['roomId'], 'one');
    await expectLater(
        online.spaces(Uri.parse('https://example.invalid/v1/rooms')),
        throwsA(isA<RecoveryOnlineFailure>()));
    expect(adapter.urls, hasLength(3));
    online.close();
    expect(adapter.closed, isTrue);
  });

  testWidgets('online read is opt-in, injectable and disposes the session',
      (tester) async {
    final reader = _Reader();
    var auth = 0;
    await tester
        .pumpWidget(MaterialApp(home: RecoveryOnlinePage(signIn: () async {
      auth++;
      return reader;
    })));
    expect(auth, 0);
    await tester.tap(find.text('Sign in to Webex'));
    await tester.pumpAndSettle();
    expect(auth, 1);
    await tester.tap(find.text('Synthetic space'));
    await tester.pumpAndSettle();
    expect(find.text('Synthetic message'), findsOneWidget);
    expect(find.byType(TextField), findsNothing);
    await tester.pumpWidget(const SizedBox());
    expect(reader.closed, isTrue);
  });
}
