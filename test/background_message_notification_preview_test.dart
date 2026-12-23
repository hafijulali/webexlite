import 'dart:convert';

import 'package:dio/dio.dart';
import 'package:flutter/services.dart';
import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:webexlite/core/services/android_message_alerts_native.dart';
import 'package:webexlite/core/services/apple_message_alerts_native.dart';
import 'package:webexlite/core/services/desktop_message_alerts_native.dart';

const _scope = 'synthetic-scope';
const _uid = 'e23b32cc-347a-42d9-9c03-12626625a0eb';

String _id(String kind, String uuid) =>
    base64.encode(utf8.encode('ciscospark://us/$kind/$uuid'));

final _room = _id('ROOM', '10000000-0000-0000-0000-000000000001');
final _own = _id('PEOPLE', '20000000-0000-0000-0000-000000000001');
final _other = _id('PEOPLE', '20000000-0000-0000-0000-000000000002');

class _Pages implements HttpClientAdapter {
  _Pages(this.created);

  final String created;
  final requests = <Uri>[];

  @override
  Future<ResponseBody> fetch(RequestOptions options, Stream<Uint8List>? stream,
      Future<void>? cancelFuture) async {
    final uri = options.uri;
    requests.add(uri);
    expect(uri.origin, 'https://webexapis.com');
    if (uri.pathSegments.length == 3) {
      final resource = uri.pathSegments[1];
      expect(uri.pathSegments.last, resource == 'people' ? _other : _room);
      return ResponseBody.fromString(
          jsonEncode(resource == 'people'
              ? {'id': _other, 'displayName': 'Mina'}
              : {'id': _room, 'type': 'group', 'title': 'Fixture room'}),
          200,
          headers: {
            Headers.contentTypeHeader: [Headers.jsonContentType]
          });
    }
    final rooms = uri.path == '/v1/rooms';
    final secondPage = uri.queryParameters['cursor'] == 'next';
    expect(uri.queryParameters['roomId'], rooms ? null : _room);
    const card = {
      'attachments': [
        {
          'contentType': 'application/vnd.microsoft.card.adaptive',
          'content': {
            'type': 'AdaptiveCard',
            'body': [
              {'type': 'TextBlock', 'text': 'Do not use card internals'}
            ],
          }
        }
      ]
    };
    final fields = secondPage
        ? [
            card,
            {
              'files': ['https://example.invalid/attachment']
            },
            {'html': '<script>hidden fixture</script>'},
          ]
        : [
            {'text': '  Synthetic plain text  '},
            {'markdown': '**Release** [review](https://example.invalid/path)'},
            {'html': '<p>Plan &amp; review</p><iframe>hidden fixture</iframe>'},
            card,
          ];
    final rows = rooms
        ? [
            {'id': _room, 'type': 'group', 'title': 'Fixture room'}
          ]
        : [
            for (final (index, payload) in fields.indexed)
              {
                'id': _id('MESSAGE',
                    '30000000-0000-0000-0000-00000000000${secondPage ? index + 5 : index + 1}'),
                'roomId': _room,
                'personId': _other,
                'created': created,
                ...payload,
              }
          ];
    return ResponseBody.fromString(jsonEncode({'items': rows}), 200, headers: {
      Headers.contentTypeHeader: [Headers.jsonContentType],
      if (!rooms && !secondPage)
        'link': [
          '<https://webexapis.com/v1/messages?roomId=${Uri.encodeQueryComponent(_room)}&cursor=next>; rel="next"'
        ],
    });
  }

  @override
  void close({bool force = false}) {}
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  final messenger =
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;

  for (final (label, channel, run, favorites) in [
    (
      'Android scheduled',
      const MethodChannel('webexlite/message_alert_work'),
      runMessageAlertWorker,
      false
    ),
    (
      'Android favorites',
      const MethodChannel('webexlite/message_alert_work'),
      runMessageAlertWorker,
      true
    ),
    (
      'iOS refresh',
      const MethodChannel('webexlite/apple_message_alert_run_v1'),
      runAppleMessageAlertWorker,
      false
    ),
    (
      'Linux background',
      const MethodChannel('webexlite/desktop_message_alert_worker'),
      runDesktopMessageAlertWorker,
      false
    ),
  ]) {
    test('$label posts verified bodies through the native bridge', () async {
      final android = label.startsWith('Android');
      final now = DateTime.now().toUtc();
      final lease = {
        'scope': _scope,
        'uid': _uid,
        'epoch': 2,
        'person': _own,
        'access': 'synthetic-access',
        'expiry': now.add(const Duration(minutes: 2)).millisecondsSinceEpoch,
        'enabled': true,
        'rooms': <String, bool>{},
      };
      if (android) {
        FlutterSecureStorage.setMockInitialValues({
          'webexlite.android.message-alert.access.v1': jsonEncode({
            ...lease,
            'preferences': {'enabled': true, 'rooms': <String, bool>{}},
            'favoriteIds': [_room],
          }),
        });
      }
      final bodies = <Object?>[];
      final diagnostics = <Object?>[];
      final finishes = <Object?>[];
      messenger.setMockMethodCallHandler(channel, (call) async {
        switch (call.method) {
          case 'remaining':
            return 10000;
          case 'start':
            return {
              'scope': _scope,
              'deferUntil': 0,
              'since': now
                  .subtract(const Duration(minutes: 5))
                  .millisecondsSinceEpoch,
              if (favorites) 'favorites': true,
            };
          case 'readLease':
            return lease;
          case 'valid':
          case 'checkpoint':
            return true;
          case 'post':
            final arguments = call.arguments as Map;
            bodies.add(arguments['body']);
            expect(arguments['title'], 'Fixture room');
            final tap = android ? arguments : arguments['tap'] as Map;
            expect(tap['roomId'], _room);
            expect(tap['accountUid'], _uid);
            expect((arguments[android ? 'delivery' : 'key'] as String),
                startsWith('$_uid/2/'));
            if (!android) {
              expect(tap, isNot(contains('body')));
              expect(tap, isNot(contains('title')));
            }
            return 'posted';
          case 'finish':
            finishes.add(call.arguments);
            return null;
          case 'diagnostic':
          case 'activity':
            diagnostics.add(call.arguments);
            return null;
          default:
            fail('Unexpected worker method: ${call.method}');
        }
      });
      addTearDown(() => messenger.setMockMethodCallHandler(channel, null));
      final pages =
          _Pages(now.subtract(const Duration(minutes: 1)).toIso8601String());
      await run(adapter: pages);
      expect(
        finishes,
        [
          if (android)
            true
          else if (channel.name == 'webexlite/desktop_message_alert_worker')
            {'result': 'completed'}
          else
            'completed',
        ],
        reason: diagnostics.join(', '),
      );
      expect(pages.requests.map((uri) => uri.pathSegments.take(2).join('/')), [
        if (!favorites) 'v1/rooms',
        'v1/messages',
        if (favorites) 'v1/rooms',
        'v1/people',
        'v1/messages',
      ]);
      expect(
          bodies,
          [
            'Synthetic plain text',
            'Release review',
            'Plan & review',
            'New card',
            'New card',
            'New attachment',
            'Message content unavailable',
          ].map((preview) => 'Mina • $preview'));
      for (final body in bodies.cast<String>()) {
        expect(diagnostics.join(' '), isNot(contains(body)));
      }
    });
  }
}
