import 'dart:async';

import 'package:packer/notifications/notification_platform.dart';

import 'notification_tap_payload.dart';
import 'saved_messages.dart';

/// Delivers due reminders while the app process is active.
class ReminderDueMonitor {
  ReminderDueMonitor({
    required SavedMessages Function() savedMessages,
    required NotificationPlatform platform,
    required String accountUid,
    required int notificationEpoch,
    required bool Function() isCurrent,
    Duration interval = const Duration(seconds: 30),
    DateTime Function()? clock,
  })  : _savedMessages = savedMessages,
        _platform = platform,
        _accountUid = accountUid,
        _notificationEpoch = notificationEpoch,
        _isCurrent = isCurrent,
        _interval = interval,
        _clock = clock ?? DateTime.now;

  final SavedMessages Function() _savedMessages;
  final NotificationPlatform _platform;
  final String _accountUid;
  final int _notificationEpoch;
  final bool Function() _isCurrent;
  final Duration _interval;
  final DateTime Function() _clock;
  final Set<String> _delivered = {};
  Timer? _timer;
  bool _checking = false;
  bool _disposed = false;

  void resume() {
    if (_disposed || _timer != null) return;
    unawaited(check());
    _timer = Timer.periodic(_interval, (_) => unawaited(check()));
  }

  void pause() {
    _timer?.cancel();
    _timer = null;
  }

  Future<void> check() async {
    if (_disposed || _checking || !_isCurrent()) return;
    _checking = true;
    try {
      for (final reminder in _savedMessages().dueReminders(_clock())) {
        if (_disposed || !_isCurrent()) return;
        if (!_delivered.add(reminder.id)) continue;
        final content = RoutedNotificationContent(
          title: 'Webex Lite reminder',
          body: 'A message you marked for follow-up is due.',
          target: NotificationTapPayload(
            roomId: reminder.roomId,
            accountUid: _accountUid,
            notificationEpoch: _notificationEpoch,
            eventId: reminder.id,
          ),
        );
        final result = await _platform.show(content);
        if (result != NotificationDelivery.submitted) {
          _delivered.remove(reminder.id);
        }
      }
    } finally {
      _checking = false;
    }
  }

  void dispose() {
    _disposed = true;
    pause();
    _delivered.clear();
  }
}
