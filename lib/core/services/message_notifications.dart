import 'dart:async';
import 'dart:convert';
import 'package:flutter/foundation.dart';
import 'package:webexapis/routes/rooms/model.dart';
import 'package:webexapis/webexapis.dart';
import 'notification_platform.dart';

class NotificationIntent {
  const NotificationIntent._(this.roomId, this._session);
  final String roomId;
  final _NotificationSession _session;
}

class _NotificationSession {
  _NotificationSession(this.api);
  final WebexApis api;
  final seen = <String>{};
  final inflight = <String>{};
  Future<Map<String, dynamic>>? identity;
  int working = 0;
}

/// Mercury is only an invalidation signal. Content, identity and click targets
/// must be verified through REST and are scoped to this in-memory login session.
class MessageNotifications extends ChangeNotifier {
  MessageNotifications({required this.platform, this.onDiagnostic});
  final NotificationPlatform platform;
  final void Function(String message)? onDiagnostic;
  static const _timeout = Duration(seconds: 8);
  _NotificationSession? _session;
  NotificationIntent? _pending;
  final _visibleRooms = <Object, String? Function()>{};
  Future<void> _platformWork = Future.value();
  NotificationIntent? get pending => _pending;
  bool isBoundTo(WebexApis api) => identical(_session?.api, api);

  void _diagnose(String message) {
    try {
      // Deliberately exclude exceptions, API responses, identities and content.
      onDiagnostic?.call(message);
    } catch (_) {/* Logging must not break optional notification delivery. */}
  }

  Future<void> initialize() async {
    try {
      await platform.initialize().timeout(_timeout);
    } catch (_) {
      _diagnose('Notification initialization failed');
    }
  }

  void bind(WebexApis api) {
    if (identical(_session?.api, api)) return; // Refresh is not a new account.
    if (_session != null) endSession();
    _session = _NotificationSession(api);
  }

  void endSession() {
    _session = null;
    _pending = null;
    _visibleRooms.clear();
    Future<void> clear() async {
      try {
        await platform.clear().timeout(_timeout);
      } catch (_) {}
    }

    // Remove already displayed items immediately and invalidate native pending
    // creations, even while a show callback is still waiting for acceptance.
    final immediateClear = clear();
    // Serialize cancellation behind a platform show already in progress, and
    // before new-account deliveries, so late native work cannot resurrect it.
    _platformWork = _platformWork.then((_) async {
      await immediateClear;
      await clear();
    });
    notifyListeners();
  }

  bool isCurrent(NotificationIntent intent, WebexApis api) =>
      identical(_session, intent._session) && identical(_session?.api, api);

  void consume(NotificationIntent intent) {
    if (identical(_pending, intent)) _pending = null;
  }

  void trackVisibleRoom(Object owner, String? Function() visibleRoom) =>
      _visibleRooms[owner] = visibleRoom;
  void untrackVisibleRoom(Object owner) => _visibleRooms.remove(owner);

  bool _isVisible(String roomId) =>
      platform.isForeground &&
      _visibleRooms.values.any((visible) => visible() == roomId);

  void _clicked(String roomId, _NotificationSession session) {
    if (!identical(_session, session)) return;
    _pending = NotificationIntent._(roomId, session);
    notifyListeners();
  }

  Future<Room?> resolveRoom(NotificationIntent intent, WebexApis api) async {
    if (!isCurrent(intent, api)) return null;
    try {
      final data = await api.getRoom(intent.roomId).timeout(_timeout);
      if (!isCurrent(intent, api) || !_validRoom(data, intent.roomId)) {
        return null;
      }
      return Room(
          id: data['id'],
          title: data['title'],
          type: data['type'],
          creatorId: data['creatorId'] is String ? data['creatorId'] : '',
          created: data['created'] is String ? data['created'] : '');
    } catch (_) {
      return null;
    }
  }

  Future<void> handleEvent(Map<String, dynamic> frame) async {
    final session = _session;
    if (session == null || session.working >= 8) return;
    final data = frame['data'];
    if (data is! Map || data['eventType'] != 'conversation.activity') return;
    final activity = data['activity'];
    if (activity is! Map ||
        !const ['post', 'share'].contains(activity['verb'])) {
      return;
    }
    final target = activity['target'];
    if (target is! Map) return;
    // Created-message IDs are activity.id, NOT object.id (encrypted content).
    final eventMessage = _resource(activity['id'], 'MESSAGE');
    final eventRoom = _resource(target['globalId'], 'ROOM') ??
        _resource(target['id'], 'ROOM');
    if (eventMessage == null || eventRoom == null) return;
    final targetId = _resource(target['id'], 'ROOM');
    if (targetId != null && targetId.uuid != eventRoom.uuid) return;
    final key = '${eventRoom.uuid}/${eventMessage.uuid}';
    if (session.seen.contains(key) || !session.inflight.add(key)) return;
    session.working++;
    bool active() => identical(_session, session);
    try {
      if (await platform.getPermission().timeout(_timeout) !=
              NotificationPermission.granted ||
          !active()) {
        return;
      }
      final me =
          await (session.identity ??= session.api.getMe().timeout(_timeout));
      final ownId = me['id'];
      if (!active() || _resource(ownId, 'PEOPLE')?.cluster == null) return;
      // Raw UUIDs have no region. Ask REST to resolve them; do not infer a room
      // cluster from getMe (PEOPLE IDs use US even for non-US conversations).
      final room = await session.api.getRoom(eventRoom.id).timeout(_timeout);
      if (!active() || !_validRoom(room, eventRoom.id)) return;
      final canonicalRoom = _resource(room['id'], 'ROOM')!;
      final canonicalMessage = eventMessage.cluster == null
          ? _encode(canonicalRoom.cluster!, 'MESSAGE', eventMessage.uuid)
          : eventMessage.id;
      if (_resource(canonicalMessage, 'MESSAGE')?.cluster !=
          canonicalRoom.cluster) {
        return;
      }
      final message = await session.api
          .getMessage(canonicalMessage, roomId: canonicalRoom.id)
          .timeout(_timeout);
      if (!active() ||
          message['id'] != canonicalMessage ||
          message['roomId'] != canonicalRoom.id) {
        return;
      }
      final sender = _resource(message['personId'], 'PEOPLE');
      final own = _resource(ownId, 'PEOPLE')!;
      // An unverified/missing sender is not proof that the message is incoming.
      if (sender == null ||
          sender.uuid == own.uuid ||
          _isVisible(canonicalRoom.id)) {
        return;
      }
      final text = message['text'];
      final body = text is String && text.trim().isNotEmpty
          ? text.trim()
          : (message['files'] is List && (message['files'] as List).isNotEmpty
              ? 'New attachment'
              : 'New message');
      await _submit(
          NotificationContent(
              title: _clip(room['title'], 120),
              body: _clip(body, 240),
              onClick: () => _clicked(canonicalRoom.id, session)),
          session,
          visibleRoom: canonicalRoom.id);
    } catch (_) {
      // REST, permission, transport, and platform failures must not break the
      // Mercury stream. Retry identity on a later distinct message if it failed.
      if (active()) session.identity = null;
    } finally {
      session.working--;
      session.inflight.remove(key);
      session.seen.add(key);
      if (session.seen.length > 256) session.seen.remove(session.seen.first);
    }
  }

  Future<NotificationDelivery> _submit(
      NotificationContent content, _NotificationSession? session,
      {String? visibleRoom}) {
    final result = _platformWork.then((_) async {
      if (!identical(_session, session) || session == null) {
        return NotificationDelivery.failed;
      }
      if (visibleRoom != null && _isVisible(visibleRoom)) {
        return NotificationDelivery.failed;
      }
      try {
        final delivery = await platform.show(content).timeout(_timeout);
        if (delivery == NotificationDelivery.failed) {
          _diagnose('Notification submission failed');
        }
        return delivery;
      } catch (_) {
        _diagnose('Notification submission failed');
        return NotificationDelivery.failed;
      }
    });
    _platformWork =
        result.then<void>((_) {}, onError: (Object _, StackTrace __) {});
    return result;
  }

  /// Called directly from the Settings gesture, without prior asynchronous work.
  Future<NotificationPermission> enable() async {
    try {
      return await platform.requestPermission().timeout(_timeout);
    } catch (_) {
      _diagnose('Notification permission request failed');
      return NotificationPermission.unsupported;
    }
  }

  Future<NotificationDelivery> sendTest() async {
    final session = _session;
    try {
      final permission = await platform.getPermission().timeout(_timeout);
      switch (permission) {
        case NotificationPermission.denied:
          return NotificationDelivery.denied;
        case NotificationPermission.unsupported:
          return NotificationDelivery.unsupported;
        case NotificationPermission.notRequested:
          return NotificationDelivery.permissionRequired;
        case NotificationPermission.granted:
          return await _submit(
              const NotificationContent(
                  title: 'WebexLite test notification',
                  body: 'Notifications are enabled for this app.'),
              session);
      }
    } catch (_) {
      _diagnose('Notification permission check failed');
      return NotificationDelivery.failed;
    }
  }
}

String _clip(String value, int limit) =>
    value.length <= limit ? value : '${value.substring(0, limit - 1)}…';
String _encode(String cluster, String kind, String uuid) =>
    base64.encode(utf8.encode('ciscospark://$cluster/$kind/$uuid'));
final _uuid = RegExp(
    r'^[0-9a-fA-F]{8}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{12}$');

class _Resource {
  _Resource(this.id, this.uuid, this.cluster);
  final String id;
  final String uuid;
  final String? cluster;
}

_Resource? _resource(dynamic value, String kind) {
  if (value is! String || value.isEmpty || value.length > 512) return null;
  if (_uuid.hasMatch(value)) return _Resource(value, value.toLowerCase(), null);
  try {
    // Webex cluster authorities may have three colon-separated components;
    // they are not an HTTP hostname:port. Parse the documented resource shape
    // rather than Uri.port, while rejecting paths, queries and userinfo.
    final decoded = utf8.decode(base64.decode(base64.normalize(value)));
    final match = RegExp(
            r'^ciscospark://([A-Za-z][A-Za-z0-9_-]{0,30}(?::[A-Za-z0-9_-]{1,31}){0,2})/([A-Z]+)/([^/]+)$')
        .firstMatch(decoded);
    if (match == null ||
        match.group(2) != kind ||
        !_uuid.hasMatch(match.group(3)!)) {
      return null;
    }
    return _Resource(value, match.group(3)!.toLowerCase(), match.group(1));
  } catch (_) {
    return null;
  }
}

bool _validRoom(Map<String, dynamic> room, String requested) {
  final actual = _resource(room['id'], 'ROOM');
  final expected = _resource(requested, 'ROOM');
  return actual?.cluster != null &&
      expected != null &&
      actual!.uuid == expected.uuid &&
      (expected.cluster == null || actual.id == requested) &&
      room['title'] is String &&
      const ['direct', 'group'].contains(room['type']);
}
