import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'package:webexapis/webexapis.dart';

import '../accounts/account_model.dart';
import 'message_notification_preview.dart';

enum MeetingStatus {
  scheduled('Scheduled'),
  inProgress('In Progress'),
  cancelled('Cancelled');

  const MeetingStatus(this.label);
  final String label;

  static MeetingStatus? fromWebex(Map<String, dynamic> row) =>
      switch (row['state']) {
        'scheduled' ||
        'ready'
            when row['meetingType'] == null ||
                row['meetingType'] == 'scheduledMeeting' =>
          scheduled,
        'inProgress' when row['meetingType'] != 'meetingSeries' => inProgress,
        'canceled' || 'cancelled' => cancelled,
        _ => null,
      };
}

class MeetingNotifications {
  static const channel = MethodChannel('webexlite/meeting_notifications');
  static const leadOptions = [0, 5, 10, 15, 30, 60];
  static bool get supported =>
      !kIsWeb && defaultTargetPlatform == TargetPlatform.android;

  WebexApis? _api;
  String? _owner;
  bool _bound = false;

  Future<void> bind(WebexApis? api, AccountRecord? account) async {
    final owner = account?.authState == AccountAuthState.signedIn
        ? [account!.uid, account.notificationEpoch].join('/')
        : null;
    _api = api;
    if (_bound && _owner == owner) return;
    _bound = true;
    _owner = owner;
    if (!supported) return;
    if (!await _call('bind', owner) && _owner == owner) _bound = false;
  }

  Future<void> fetched(WebexApis api, Iterable<Object?> rows) async {
    final owner = _owner;
    if (!supported || owner == null || !identical(_api, api)) return;
    final meetings = <Map<String, Object>>[];
    for (final row in rows.whereType<Map<String, dynamic>>()) {
      final id = row['id'];
      if (id is! String ||
          id.isEmpty ||
          id.length > 512 ||
          row['meetingType'] == 'meetingSeries') {
        continue;
      }
      final rawStart = row['start'];
      final start = rawStart is String &&
              RegExp(r'(?:Z|[+-]\d\d:\d\d)$').hasMatch(rawStart)
          ? DateTime.tryParse(rawStart)
          : null;
      final title = notificationLabel(row['title'], limit: 120);
      meetings.add({
        'id': id,
        if (MeetingStatus.fromWebex(row) == MeetingStatus.scheduled &&
            start != null &&
            title != null) ...{
          'title': title,
          'start': start.millisecondsSinceEpoch,
        },
      });
    }
    if (meetings.isNotEmpty) {
      await _call('fetched', {'owner': owner, 'meetings': meetings});
    }
  }

  Future<bool> _call(String method, Object? arguments) async {
    try {
      await channel.invokeMethod<void>(method, arguments);
      return true;
    } on PlatformException {
      // Notification scheduling cannot block meeting fetch or account setup.
    } on MissingPluginException {
      // No scheduler in a nonstandard embedding.
    } on FlutterError {
      // Headless storage maintenance can run before a Flutter binding exists.
    }
    return false;
  }
}

final meetingNotifications = MeetingNotifications();
