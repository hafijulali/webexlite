import 'dart:convert';

import 'package:packer/notifications/notification_platform.dart';

import '../accounts/account_model.dart';

/// Non-secret routing data that remains meaningful after a process restart.
class NotificationTapPayload {
  NotificationTapPayload({
    required this.roomId,
    required this.accountUid,
    required this.notificationEpoch,
    required this.eventId,
  }) {
    validateAccountUid(accountUid);
    validateAccountUid(eventId);
    if (notificationEpoch < 0 || !_canonicalRoom(roomId)) {
      throw const FormatException('Invalid notification target');
    }
  }

  final String roomId;
  final String accountUid;
  final int notificationEpoch;
  final String eventId;

  Map<String, String> toMap() => {
        'version': '1',
        'roomId': roomId,
        'accountUid': accountUid,
        'notificationEpoch': '$notificationEpoch',
        'eventId': eventId,
      };

  static NotificationTapPayload? parse(Map<String, String?>? value) {
    if (value == null || value.length != 5 || value['version'] != '1') {
      return null;
    }
    try {
      final epoch = int.parse(value['notificationEpoch']!);
      if ('$epoch' != value['notificationEpoch']) return null;
      return NotificationTapPayload(
        roomId: value['roomId']!,
        accountUid: value['accountUid']!,
        notificationEpoch: epoch,
        eventId: value['eventId']!,
      );
    } catch (_) {
      return null;
    }
  }

  static bool _canonicalRoom(String value) {
    if (value.isEmpty || value.length > 512) return false;
    try {
      final decoded = utf8.decode(base64.decode(base64.normalize(value)));
      return RegExp(
              r'^ciscospark://[A-Za-z][A-Za-z0-9_-]{0,30}(?::[A-Za-z0-9_-]{1,31}){0,2}/ROOM/[0-9a-fA-F]{8}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{12}$')
          .hasMatch(decoded);
    } catch (_) {
      return false;
    }
  }
}

class RoutedNotificationContent extends NotificationContent {
  const RoutedNotificationContent({
    required super.title,
    required super.body,
    required this.target,
    this.deliveryKey,
    super.onClick,
  });

  final NotificationTapPayload target;
  final String? deliveryKey;
}

abstract interface class NotificationIntentSource {
  void setIntentHandler(void Function(NotificationTapPayload)? handler);
}
