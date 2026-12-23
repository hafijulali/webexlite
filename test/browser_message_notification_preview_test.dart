@TestOn('browser')
library;

import 'dart:async';
import 'dart:js_interop';
import 'dart:js_interop_unsafe';

import 'package:flutter_test/flutter_test.dart';
import 'package:webexlite/core/services/message_notifications.dart';
import 'package:webexlite/core/services/notification_platform_web.dart';

import 'support/notification_test_fakes.dart' as fixture;

@JS('eval')
external JSAny? _evaluate(String script);

void main() {
  test('live tab passes verified previews to the browser notification body',
      () async {
    final original = globalContext['Notification'];
    final fake = _evaluate('''
      (class {
        static permission = "granted";
        constructor(title, options) {
          globalThis.syntheticNotificationBody = options.body;
          queueMicrotask(() => this.onshow?.(new Event("show")));
        }
        close() { this.onclose?.(new Event("close")); }
      })
    ''');
    globalContext['Notification'] = fake;
    addTearDown(() {
      globalContext['Notification'] = original;
      globalContext.delete('syntheticNotificationBody'.toJS);
    });

    for (final (payload, expected) in [
      ({'text': 'Synthetic text'}, 'Synthetic text'),
      (
        {'markdown': '**Synthetic** [label](https://example.invalid)'},
        'Synthetic label'
      ),
      (
        {
          'files': ['https://example.invalid/file']
        },
        'New attachment'
      ),
      (<String, Object?>{}, 'Message content unavailable'),
    ]) {
      final platform = BrowserNotificationPlatform();
      final notifications = MessageNotifications(platform: platform);
      final api = fixture.NotificationApi()
        ..pendingMessage = (Completer<Map<String, dynamic>>()
          ..complete({
            'id': fixture.messageId,
            'roomId': fixture.roomId,
            'personId': fixture.otherId,
            ...payload,
          }));
      notifications.bind(api);
      try {
        await notifications.handleEvent(fixture.event());
        expect((globalContext['syntheticNotificationBody'] as JSString).toDart,
            expected);
      } finally {
        await platform.clear();
        notifications.dispose();
      }
    }
  });
}
