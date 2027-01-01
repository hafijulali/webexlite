import 'package:flutter/foundation.dart';
import 'package:webexlite/core/theme/material_compat.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:webexlite/core/services/chat_notification_preferences.dart';
import 'package:webexlite/core/services/meeting_notifications.dart';
import 'package:webexlite/core/services/message_notifications.dart';
import 'package:webexlite/screens/settings_page/notifications_page.dart';

import 'support/notification_test_fakes.dart';

void main() {
  testWidgets('independent Android sound settings and persisted lead control',
      (tester) async {
    debugDefaultTargetPlatformOverride = TargetPlatform.android;
    addTearDown(() => debugDefaultTargetPlatformOverride = null);
    final messenger =
        TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
    var lead = 10;
    final changed = <Object?>[];
    messenger.setMockMethodCallHandler(MeetingNotifications.channel,
        (call) async {
      switch (call.method) {
        case 'settings':
          return {
            'lead': lead,
            'messageTone': 'System default',
            'meetingTone': 'Chime'
          };
        case 'openTone':
          changed.add(call.arguments);
        case 'setLead':
          lead = call.arguments as int;
        default:
          fail('Unexpected method: ${call.method}');
      }
      return null;
    });
    addTearDown(() =>
        messenger.setMockMethodCallHandler(MeetingNotifications.channel, null));
    final notifications =
        MessageNotifications(platform: FakeNotificationPlatform());
    addTearDown(notifications.dispose);
    await tester.pumpWidget(MaterialApp(
      home: NotificationsPage(
        preferences: ChatNotificationPreferences(
            read: (_) => null, write: (_, __) async {}),
        notifications: notifications,
        accountId: 'synthetic',
      ),
    ));
    await tester.pumpAndSettle();
    expect(find.text('System default'), findsOneWidget);
    expect(find.text('Chime'), findsOneWidget);
    await tester.tap(find.text('Message tone'));
    await tester.tap(find.text('Meeting tone'));
    expect(changed, ['message', 'meeting']);
    await tester.tap(find.text('10 minutes'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('15 minutes').last);
    await tester.pumpAndSettle();
    expect(lead, 15);
    expect(find.text('15 minutes'), findsOneWidget);
  });
}
