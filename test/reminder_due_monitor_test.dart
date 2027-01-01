import 'package:flutter_test/flutter_test.dart';
import 'package:packer/notifications/notification_platform.dart';
import 'package:webexlite/core/services/notification_tap_payload.dart';
import 'package:webexlite/core/services/reminder_due_monitor.dart';
import 'package:webexlite/core/services/saved_messages.dart';

class _Platform implements NotificationPlatform {
  final shown = <NotificationContent>[];
  NotificationDelivery result = NotificationDelivery.submitted;
  @override
  bool get isForeground => true;
  @override
  Future<void> initialize() async {}
  @override
  Future<NotificationPermission> getPermission() async =>
      NotificationPermission.granted;
  @override
  Future<NotificationPermission> requestPermission() async =>
      NotificationPermission.granted;
  @override
  Future<NotificationDelivery> show(NotificationContent content) async {
    shown.add(content);
    return result;
  }

  @override
  Future<void> clear() async {}
}

void main() {
  test('delivers each due reminder once and preserves its message target',
      () async {
    var now = DateTime.utc(2027, 1, 1, 12);
    final values = <String, Object>{};
    final saved = SavedMessages(
      accountId: 'f3b072ad-3a80-4a81-999d-355dfb04e981',
      store: SavedMessagesStorePort(
        read: (key) => values[key],
        write: (key, value) async => values[key] = value,
      ),
      clock: () => now,
    );
    final reminderId = await saved.setReminder(
      roomId:
          'Y2lzY29zcGFyazovL3VzL1JPT00vOTQ3NTA4MjAtYWRmMy0xMWVlLWI0OWUtNGJlNjU1YWRmNTlm',
      messageId: 'message-id',
      dueAt: now.add(const Duration(minutes: 1)),
    );
    final platform = _Platform();
    final monitor = ReminderDueMonitor(
      savedMessages: () => saved,
      platform: platform,
      accountUid: 'f3b072ad-3a80-4a81-999d-355dfb04e981',
      notificationEpoch: 1,
      isCurrent: () => true,
      clock: () => now,
    );
    await monitor.check();
    expect(platform.shown, isEmpty);
    now = now.add(const Duration(minutes: 1));
    await monitor.check();
    await monitor.check();
    expect(platform.shown, hasLength(1));
    final content = platform.shown.single as RoutedNotificationContent;
    expect(content.target.eventId, reminderId);
    expect(content.target.roomId, saved.reminders.single.roomId);
    expect(content.target.accountUid, 'f3b072ad-3a80-4a81-999d-355dfb04e981');
    monitor.dispose();
  });

  test('retries after platform delivery fails', () async {
    final now = DateTime.utc(2027, 1, 1, 12);
    final values = <String, Object>{};
    final saved = SavedMessages(
      accountId: 'f3b072ad-3a80-4a81-999d-355dfb04e981',
      store: SavedMessagesStorePort(
        read: (key) => values[key],
        write: (key, value) async => values[key] = value,
      ),
      clock: () => now,
    );
    await saved.setReminder(
      roomId:
          'Y2lzY29zcGFyazovL3VzL1JPT00vOTQ3NTA4MjAtYWRmMy0xMWVlLWI0OWUtNGJlNjU1YWRmNTlm',
      messageId: 'message-id',
      dueAt: now,
    );
    final platform = _Platform()..result = NotificationDelivery.failed;
    final monitor = ReminderDueMonitor(
      savedMessages: () => saved,
      platform: platform,
      accountUid: 'f3b072ad-3a80-4a81-999d-355dfb04e981',
      notificationEpoch: 1,
      isCurrent: () => true,
      clock: () => now,
    );
    await monitor.check();
    platform.result = NotificationDelivery.submitted;
    await monitor.check();
    expect(platform.shown, hasLength(2));
    monitor.dispose();
  });
}
