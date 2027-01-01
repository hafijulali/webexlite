import 'dart:convert';

import 'package:dio/dio.dart';
import 'package:webexlite/core/theme/material_compat.dart';
import 'package:flutter_bloc/flutter_bloc.dart';
import 'package:webexapis/routes/messages/model.dart';
import 'package:webexapis/webexapis.dart';
import 'package:webexlite/core/services/app_update_controller.dart';
import 'package:webexlite/core/services/app_update_platform.dart';
import 'package:webexlite/core/services/message_attachments.dart';
import 'package:webexlite/core/services/message_notifications.dart';
import 'package:webexlite/core/services/notification_platform.dart';
import 'package:webexlite/core/services/recovery_online_reader.dart';
import 'package:webexlite/core/services/webex_rest_transport.dart';
import 'package:webexlite/screens/meetings_page/meeting_info_page/meeting_info_page.dart';
import 'package:webexlite/screens/messages_page/bloc/messages_bloc.dart';
import 'package:webexlite/screens/messages_page/messages_page.dart';
import 'package:webexlite/screens/messages_page/widgets/message_composer.dart';
import 'package:webexlite/screens/profile_page/profile_page.dart';
import 'package:webexlite/screens/settings_page/app_updates_page.dart';

Widget liveFixtureSurface(WebexApis api, String fixtureJson) {
  final fixture = (jsonDecode(fixtureJson) as Map).cast<String, String>();
  final room = fixture['room'];
  final message = fixture['message'];
  return switch (fixture['flow']) {
    'room-details' => ProfilePage(roomId: room!),
    'group-status' || 'direct-presence' => _RoomStatusFixture(
        room: room!, direct: fixture['flow'] == 'direct-presence'),
    'self-profile' => const ProfilePage(),
    'person-profile' => ProfilePage(personEmail: fixture['email']!),
    'meeting-details' => MeetingInfoPage(meetingId: fixture['meeting']!),
    'memberships' => Scaffold(
        body: Align(
          alignment: Alignment.bottomCenter,
          child: MessageComposer(roomId: room!),
        ),
      ),
    'history' || 'exact-message' || 'thread' => BlocProvider<MessagesBloc>(
        create: (_) => MessagesBloc(webexApis: api),
        child: MessagesPage(
          roomId: room!,
          roomTitle: 'Fixture conversation',
          roomType: 'group',
          // The real navigation path revalidates and renders the live message.
          // The seed carries IDs only and cannot supply the expected text.
          initialMessage: message == null
              ? null
              : Message(id: message, roomId: room, roomType: 'group'),
        ),
      ),
    'recovery' => _RecoveryFixture(room: room!),
    'notification-rest' || 'rest-poll' => _NotificationFixture(
        room: room!, message: message, marker: fixture['marker']!),
    'attachment' => _AttachmentFixture(content: fixture['content']!),
    'update' => const _UpdateFixture(),
    _ => throw StateError('Unknown fixture flow'),
  };
}

class _RoomStatusFixture extends StatefulWidget {
  const _RoomStatusFixture({required this.room, required this.direct});

  final String room;
  final bool direct;

  @override
  State<_RoomStatusFixture> createState() => _RoomStatusFixtureState();
}

class _RoomStatusFixtureState extends State<_RoomStatusFixture> {
  String _status = '';

  Future<void> _read() async {
    final api = context.read<WebexApis>();
    final reader = api as WebexRoomStatusReader;
    final cancel = CancelToken();
    try {
      if (widget.direct) {
        final self = await api.getMe();
        await reader.readDirectPresence(
            widget.room, self['id'] as String, cancel, () => mounted);
      } else {
        await reader.readAnnouncementMode(widget.room, cancel);
      }
      if (mounted) setState(() => _status = 'Room status API completed');
    } catch (_) {
      if (mounted) setState(() => _status = 'Room status API failed');
    }
  }

  @override
  Widget build(BuildContext context) => Scaffold(
        body: Column(
          children: [
            Text(_status),
            TextButton(onPressed: _read, child: const Text('Read room status')),
          ],
        ),
      );
}

class _RecoveryFixture extends StatefulWidget {
  const _RecoveryFixture({required this.room});

  final String room;

  @override
  State<_RecoveryFixture> createState() => _RecoveryFixtureState();
}

class _RecoveryFixtureState extends State<_RecoveryFixture> {
  final _reader = WebexRecoveryOnlineReader('playwright-local-placeholder');
  Uri? _next;
  bool _busy = false;
  String _status = '';
  var _page = 0;

  Future<void> _load() async {
    setState(() => _busy = true);
    try {
      final page = await _reader.messages(widget.room, _next);
      if (!mounted) return;
      setState(() {
        _next = page.next;
        _status = 'Recovery page ${++_page} decoded: ${page.rows.length}';
        _busy = false;
      });
    } catch (_) {
      if (!mounted) return;
      setState(() {
        _status = 'Recovery page failed';
        _busy = false;
      });
    }
  }

  @override
  void dispose() {
    _reader.close();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) => Scaffold(
        body: Column(
          children: [
            Text(_status),
            TextButton(
              onPressed: _busy ? null : _load,
              child: Text(_next == null
                  ? 'Read recovery page'
                  : 'Read next recovery page'),
            ),
          ],
        ),
      );
}

class _NotificationFixture extends StatefulWidget {
  const _NotificationFixture({
    required this.room,
    required this.message,
    required this.marker,
  });

  final String room;
  final String? message;
  final String marker;

  @override
  State<_NotificationFixture> createState() => _NotificationFixtureState();
}

class _NotificationFixtureState extends State<_NotificationFixture> {
  String _status = '';
  MessageNotifications? _poller;

  void _poll() {
    final api = context.read<WebexApis>();
    final sink = _NotificationSink(widget.marker, onFixture: () {
      if (mounted) setState(() => _status = 'REST poll delivered the fixture');
    });
    _poller = MessageNotifications(platform: sink)..bind(api);
    setState(() => _status = 'Watching fixture room');
    _poller!.startRestFallback(api);
  }

  @override
  void dispose() {
    _poller?.dispose();
    super.dispose();
  }

  Future<void> _verify() async {
    final api = context.read<WebexApis>();
    final sink = _NotificationSink(widget.marker);
    final notifications = MessageNotifications(platform: sink)..bind(api);
    try {
      await notifications.handleEvent({
        'data': {
          'eventType': 'conversation.activity',
          'activity': {
            'verb': 'post',
            'id': widget.message,
            'target': {'id': widget.room},
          },
        },
      });
      if (mounted) {
        setState(() => _status = sink.receivedFixture
            ? 'Verified notification sent to test sink'
            : 'Notification verification did not reach the test sink');
      }
    } finally {
      notifications.dispose();
    }
  }

  @override
  Widget build(BuildContext context) => Scaffold(
        body: Column(
          children: [
            Text(_status),
            TextButton(
              onPressed: widget.message == null
                  ? (_poller == null ? _poll : null)
                  : _verify,
              child: Text(widget.message == null
                  ? 'Start fixture REST polling'
                  : 'Verify notification fixture'),
            ),
          ],
        ),
      );
}

class _NotificationSink implements NotificationPlatform {
  _NotificationSink(this.marker, {this.onFixture});

  final String marker;
  final VoidCallback? onFixture;
  bool receivedFixture = false;

  @override
  bool get isForeground => true;

  @override
  Future<void> initialize() async {}

  @override
  Future<void> clear() async {}

  @override
  Future<NotificationPermission> getPermission() async =>
      NotificationPermission.granted;

  @override
  Future<NotificationPermission> requestPermission() => getPermission();

  @override
  Future<NotificationDelivery> show(NotificationContent content) async {
    receivedFixture = content.body.contains(marker);
    if (receivedFixture) onFixture?.call();
    return NotificationDelivery.submitted;
  }
}

class _AttachmentFixture extends StatefulWidget {
  const _AttachmentFixture({required this.content});

  final String content;

  @override
  State<_AttachmentFixture> createState() => _AttachmentFixtureState();
}

class _AttachmentFixtureState extends State<_AttachmentFixture> {
  String _status = '';

  Future<void> _read() async {
    try {
      final client = WebexAttachmentClient(context.read<WebexApis>());
      await client.request(
        Uri.https('webexapis.com', '/v1/contents/${widget.content}'),
        metadataOnly: true,
        maxBytes: 0,
      );
      if (mounted) setState(() => _status = 'Attachment metadata decoded');
    } catch (_) {
      if (mounted) setState(() => _status = 'Attachment metadata failed');
    }
  }

  @override
  Widget build(BuildContext context) => Scaffold(
        body: Column(
          children: [
            Text(_status),
            TextButton(
              onPressed: _read,
              child: const Text('Read attachment metadata'),
            ),
          ],
        ),
      );
}

class _UpdateFixture extends StatefulWidget {
  const _UpdateFixture();

  @override
  State<_UpdateFixture> createState() => _UpdateFixtureState();
}

class _UpdateFixtureState extends State<_UpdateFixture> {
  late final _controller = AppUpdateController(
    platform: createAppUpdatePlatform(),
    currentVersion: () async =>
        const String.fromEnvironment('LIVE_APP_VERSION'),
    readSetting: (_) => null,
    saveSetting: (_, __) async {},
    automaticAllowed: false,
  );

  @override
  void dispose() {
    _controller.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) => AppUpdatesPage(updates: _controller);
}
