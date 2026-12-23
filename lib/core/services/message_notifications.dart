import 'dart:async';
import 'dart:convert';
import 'package:flutter/foundation.dart';
import 'package:uuid/uuid.dart';
import 'package:webexapis/routes/rooms/model.dart';
import 'package:webexapis/webexapis.dart';
import '../accounts/account_model.dart' show validateAccountUid;
import 'message_notification_preview.dart';
import 'notification_platform.dart';
import 'chat_notification_preferences.dart';
import 'notification_tap_payload.dart';
import 'android_message_alerts.dart';
import 'app_logging.dart';
import 'apple_message_alerts.dart';
import 'desktop_message_alerts.dart';
import 'webex_rest_transport.dart';

class NotificationIntent {
  const NotificationIntent._(this.roomId, this._session, this._expiresAt);
  final String roomId;
  final _NotificationSession _session;
  final int? _expiresAt;
}

class _NotificationSession {
  _NotificationSession(
      this.api, this.accountUid, this.notificationEpoch, this.ownPersonId);
  final WebexApis api;
  final String? accountUid;
  final int? notificationEpoch;
  final String? ownPersonId;
  final started = DateTime.now().toUtc();
  final seen = <String>{};
  final inflight = <String>{};
  final queued = <String, _NotificationVerification>{};
  final senderNames = <String, (String?, DateTime)>{};
  final polledRooms = <String, (String, DateTime)>{};
  Timer? pollTimer;
  bool polling = false;
  String? lastPolledRoom;
  Future<Map<String, dynamic>>? identity;
  int working = 0;
}

class _NotificationVerification {
  _NotificationVerification(this.message, this.room);
  final _Resource message;
  final _Resource room;
  final completed = Completer<void>();
}

final _webexCreatedTime = RegExp(
  r'^([0-9]{4})-(0[1-9]|1[0-2])-(0[1-9]|[12][0-9]|3[01])'
  r'T(?:[01][0-9]|2[0-3]):[0-5][0-9]:[0-5][0-9]'
  r'(?:\.[0-9]{1,9})?(?:Z|[+-](?:[01][0-9]|2[0-3]):[0-5][0-9])$',
);

int? _webexCreatedAt(Object? value) {
  if (value is! String) return null;
  final match = _webexCreatedTime.firstMatch(value);
  if (match == null || match.end != value.length) return null;
  final year = int.parse(match.group(1)!);
  final month = int.parse(match.group(2)!);
  final day = int.parse(match.group(3)!);
  // DateTime.parse rolls impossible calendar dates into the next month.
  if (day > DateTime.utc(year, month + 1, 0).day) return null;
  final time = DateTime.tryParse(value)?.millisecondsSinceEpoch;
  return time != null && time > 0 ? time : null;
}

Future<void> _rememberVisibleAlert(String key, {int? createdAt}) {
  if (isDesktopMessageAlertTarget) {
    return rememberVisibleDesktopMessageAlert(key, createdAt: createdAt);
  }
  return defaultTargetPlatform == TargetPlatform.iOS
      ? rememberVisibleAppleMessageAlert(key)
      : rememberVisibleAndroidAlert(key);
}

/// Mercury is only an invalidation signal. Content, identity and click targets
/// must be verified through REST and are scoped to this in-memory login session.
class MessageNotifications extends ChangeNotifier {
  MessageNotifications(
      {required this.platform,
      this.onDiagnostic,
      this.preferences,
      this.isRoomBlocked,
      this.onPermissionGranted,
      DateTime Function()? clock})
      : _clock = clock ?? DateTime.now {
    final source = platform;
    if (source is NotificationIntentSource) {
      (source as NotificationIntentSource).setIntentHandler(_receiveIntent);
    }
  }
  final NotificationPlatform platform;
  final VoidCallback? onPermissionGranted;
  final ChatNotificationPreferences? preferences;
  final bool Function(String roomId)? isRoomBlocked;
  final void Function(String message)? onDiagnostic;
  final DateTime Function() _clock;
  static const _timeout = Duration(seconds: 8);
  static const _maxVerifications = 8;
  static const _maxQueuedVerifications = 128;
  _NotificationSession? _session;
  WebexApis? _pendingRestFallback;
  NotificationIntent? _pending;
  NotificationIntent? _routedColdIntent;
  final _waitingIntents = <NotificationTapPayload>[];
  final _receivedIntents = <String>{};
  final _visibleRooms = <Object, String? Function()>{};
  Future<void> _platformWork = Future.value();
  bool _expired(int? expiresAt) =>
      expiresAt != null && _clock().millisecondsSinceEpoch >= expiresAt;

  NotificationIntent? get pending {
    final intent = _pending;
    if (intent == null ||
        _expired(intent._expiresAt) ||
        _blocked(intent.roomId)) {
      return null;
    }
    return intent;
  }

  bool _blocked(String roomId) => isRoomBlocked?.call(roomId) ?? false;
  bool isBoundTo(WebexApis api) => identical(_session?.api, api);

  Future<Map<String, dynamic>> _identityFor(_NotificationSession session) =>
      session.ownPersonId != null
          ? Future.value({'id': session.ownPersonId})
          : session.api.getMe().timeout(_timeout);

  /// Resolve identity from canonical saved account authority when available,
  /// otherwise through REST. Never trust arbitrary cached profiles or tokens.
  Future<String?> identify(WebexApis api) async {
    final session = _session;
    if (session == null || !identical(session.api, api)) return null;
    Future<Map<String, dynamic>>? request;
    try {
      request = session.identity ??= _identityFor(session);
      final me = await request;
      if (!identical(_session, session)) return null;
      final person = _resource(me['id'], 'PEOPLE');
      if (person?.cluster != null) return person!.id;
    } catch (_) {/* An optional identity lookup must not break the UI. */}
    if (identical(_session, session) && identical(session.identity, request)) {
      session.identity = null;
    }
    return null;
  }

  void _diagnose(String message) {
    try {
      // Deliberately exclude exceptions, API responses, identities and content.
      onDiagnostic?.call(message);
    } catch (_) {/* Logging must not break optional notification delivery. */}
  }

  Future<void> initialize() async {
    try {
      await platform.initialize().timeout(_timeout);
      if (onPermissionGranted != null &&
          await platform.getPermission().timeout(_timeout) ==
              NotificationPermission.granted) {
        onPermissionGranted?.call();
      }
    } catch (_) {
      _diagnose('Notification initialization failed');
    }
  }

  void bind(WebexApis api,
      {String? accountUid, int? notificationEpoch, String? ownPersonId}) {
    String? trustedPersonId;
    if (accountUid != null &&
        notificationEpoch != null &&
        notificationEpoch >= 0 &&
        _resource(ownPersonId, 'PEOPLE')?.cluster != null) {
      try {
        validateAccountUid(accountUid);
        trustedPersonId = ownPersonId;
      } on FormatException {
        // Without canonical account authority, use the verified REST fallback.
      }
    }
    if (identical(_session?.api, api) &&
        _session?.accountUid == accountUid &&
        _session?.notificationEpoch == notificationEpoch &&
        _session?.ownPersonId == trustedPersonId) {
      return;
    }
    final fallbackRequested = identical(_pendingRestFallback, api);
    if (_session != null) endSession();
    _pendingRestFallback = null;
    _session = _NotificationSession(
        api, accountUid, notificationEpoch, trustedPersonId);
    if (fallbackRequested) startRestFallback(api);
    _drainIntents();
  }

  /// A validated database replacement discards the old account namespace,
  /// unlike an ordinary detach before switching to another saved account.
  void discardPendingIntents() {
    _waitingIntents.clear();
    _pending = null;
    _routedColdIntent = null;
    notifyListeners();
  }

  void endSession() {
    _pendingRestFallback = null;
    final session = _session;
    _session = null;
    session?.pollTimer?.cancel();
    if (session != null) {
      for (final work in session.queued.values) {
        work.completed.complete();
      }
      session.queued.clear();
    }
    _pending = null;
    _routedColdIntent = null;
    // Startup and account switches both detach before binding their account.
    // Keep bounded durable targets until that account is ready; UID/epoch
    // matching rejects targets revoked by logout, re-login or backup restore.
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

  void _receiveIntent(NotificationTapPayload target) {
    if (!_receivedIntents.add(target.eventId)) return;
    if (_receivedIntents.length > 256) {
      _receivedIntents.remove(_receivedIntents.first);
    }
    if (target.expiresAt != null) {
      final session = _session;
      if (_expired(target.expiresAt) ||
          (session?.accountUid != null &&
              (session?.accountUid != target.accountUid ||
                  session?.notificationEpoch != target.notificationEpoch))) {
        return;
      }
      _waitingIntents.removeWhere((target) => target.expiresAt != null);
    }
    if (_waitingIntents.length == 16) _waitingIntents.removeAt(0);
    _waitingIntents.add(target);
    _drainIntents();
  }

  void _drainIntents() {
    final session = _session;
    if (session == null || session.accountUid == null) return;
    NotificationTapPayload? latest;
    _waitingIntents.removeWhere((target) {
      if (_expired(target.expiresAt)) return true;
      if (target.accountUid != session.accountUid) {
        return target.expiresAt != null;
      }
      if (target.notificationEpoch == session.notificationEpoch &&
          !_blocked(target.roomId)) {
        latest = target;
      }
      // The matching account is ready: an obsolete login must never navigate.
      return true;
    });
    if (latest != null) {
      _clicked(latest!.roomId, session, expiresAt: latest!.expiresAt);
    }
  }

  @override
  void dispose() {
    final source = platform;
    if (source is NotificationIntentSource) {
      (source as NotificationIntentSource).setIntentHandler(null);
    }
    super.dispose();
  }

  /// Restricted OAuth integrations can use REST but cannot register for Mercury.
  /// Poll only after connection failure, without requesting broader permissions.
  void startRestFallback(WebexApis api) {
    final session = _session;
    if (session == null) {
      // Connection failure may arrive before the awaited session update binds
      // this coordinator. Keep intent only for the exact API awaiting binding.
      _pendingRestFallback = api;
      return;
    }
    if (!identical(session.api, api) || session.pollTimer != null) {
      return;
    }
    session.pollTimer = Timer.periodic(const Duration(seconds: 15), (_) {
      unawaited(_poll(session));
    });
    _diagnose('Incoming message alerts using 15-second REST fallback');
    unawaited(_poll(session));
  }

  Future<void> _poll(_NotificationSession session) async {
    bool active() => identical(_session, session);
    if (!active() || session.polling) return;
    session.polling = true;
    final clock = Stopwatch()..start();
    recordForegroundAlertWorker('start', 'invoked');
    var outcome = 'skip';
    var reason = 'authority_unavailable';
    try {
      final permission = await platform.getPermission().timeout(_timeout);
      if (!active()) return;
      if (permission != NotificationPermission.granted) {
        reason = 'permission_denied';
        return;
      }
      final response = await session.api.getRooms(max: 100).timeout(_timeout);
      if (!active()) return;
      final rooms = response['items'];
      if (rooms is! List) {
        outcome = 'failure';
        reason = 'invalid_response';
        return;
      }
      final ordered = rooms.take(100).toList();
      final last = ordered.indexWhere(
          (room) => room is Map && room['id'] == session.lastPolledRoom);
      final start = last < 0 ? 0 : (last + 1) % ordered.length;
      final me = await (session.identity ??= _identityFor(session));
      final own = _resource(me['id'], 'PEOPLE');
      if (!active() || own?.cluster == null) return;
      var requests = 0;
      var roomOutcome = 'complete';
      var roomReason = 'scan_complete';
      for (var offset = 0; offset < ordered.length; offset++) {
        if (!active() || requests >= 8) break;
        final rawRoom = ordered[(start + offset) % ordered.length];
        if (rawRoom is! Map) continue;
        final room = _resource(rawRoom['id'], 'ROOM');
        final hint = rawRoom['lastActivity'];
        final activity = hint is String ? DateTime.tryParse(hint) : null;
        if (room == null ||
            activity == null ||
            !activity.isAfter(session.started)) {
          continue;
        }
        final previous = session.polledRooms[room.id];
        if (previous?.$1 == hint) continue;
        requests++;
        session.lastPolledRoom = room.id;
        try {
          final page = await session.api
              .getMessages(roomId: room.id, max: 100)
              .timeout(_timeout);
          if (!active()) return;
          final items = page['items'];
          if (items is! List) continue;
          final cutoff = previous?.$2 ?? session.started;
          final candidates = <(DateTime, _Resource)>[];
          for (final item in items.take(100)) {
            if (item is! Map || item['roomId'] != room.id) continue;
            final id = _resource(item['id'], 'MESSAGE');
            final created = item['created'];
            final time = created is String ? DateTime.tryParse(created) : null;
            final sender = _resource(item['personId'], 'PEOPLE');
            if (id != null &&
                time != null &&
                time.isAfter(cutoff) &&
                sender != null &&
                sender.uuid != own!.uuid) {
              candidates.add((time, id));
            }
          }
          candidates.sort((a, b) => b.$1.compareTo(a.$1));
          if (candidates.isNotEmpty) {
            // Coalesce a room's burst into its newest incoming message, never
            // letting a later own message hide it. Re-verify content via REST.
            final newest = candidates.first;
            await handleEvent({
              'data': {
                'eventType': 'conversation.activity',
                'activity': {
                  'verb': 'post',
                  'id': newest.$2.id,
                  'target': {'id': room.id}
                }
              }
            });
            if (!active()) return;
            if (!session.seen.contains('${room.uuid}/${newest.$2.uuid}')) {
              continue;
            }
          }
          session.polledRooms.remove(room.id);
          session.polledRooms[room.id] = (
            hint as String,
            candidates.isEmpty ? cutoff : candidates.first.$1
          );
          if (session.polledRooms.length > 100) {
            session.polledRooms.remove(session.polledRooms.keys.first);
          }
        } catch (error) {
          if (error is TimeoutException) {
            roomOutcome = 'timeout';
            roomReason = 'request_timeout';
          } else if (roomOutcome != 'timeout') {
            roomOutcome = 'retry';
            roomReason = 'room_retry';
          }
          if (active()) _diagnose('Incoming message REST room check failed');
        }
      }
      if (active()) {
        outcome = roomOutcome;
        reason = roomReason;
      }
    } catch (error) {
      if (active()) {
        outcome = error is TimeoutException ? 'timeout' : 'failure';
        reason = error is TimeoutException ? 'request_timeout' : 'scan_failed';
        session.identity = null;
        _diagnose('Incoming message REST reconciliation failed');
      }
    } finally {
      session.polling = false;
      recordForegroundAlertWorker(outcome, reason, clock);
    }
  }

  bool isCurrent(NotificationIntent intent, WebexApis api) =>
      identical(_session, intent._session) &&
      identical(_session?.api, api) &&
      !_blocked(intent.roomId) &&
      (intent._expiresAt == null ||
          (identical(_routedColdIntent, intent) &&
              !_expired(intent._expiresAt)));

  void consume(NotificationIntent intent) {
    if (identical(_pending, intent)) _pending = null;
  }

  void trackVisibleRoom(Object owner, String? Function() visibleRoom) =>
      _visibleRooms[owner] = visibleRoom;
  void untrackVisibleRoom(Object owner) => _visibleRooms.remove(owner);

  bool _isVisible(String roomId) =>
      platform.isForeground &&
      _visibleRooms.values.any((visible) => visible() == roomId);

  void _clicked(String roomId, _NotificationSession session, {int? expiresAt}) {
    if (!identical(_session, session) || _blocked(roomId)) return;
    final intent = NotificationIntent._(roomId, session, expiresAt);
    _pending = intent;
    _routedColdIntent = expiresAt == null ? null : intent;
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
    if (session == null) return;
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
    if (eventMessage == null || eventRoom == null || _blocked(eventRoom.id)) {
      return;
    }
    final targetId = _resource(target['id'], 'ROOM');
    if (targetId != null && targetId.uuid != eventRoom.uuid) return;
    final key = '${eventRoom.uuid}/${eventMessage.uuid}';
    if (session.seen.contains(key) || session.inflight.contains(key)) return;
    final queued = session.queued[key];
    if (queued != null) return queued.completed.future;
    if (session.working >= _maxVerifications) {
      if (session.queued.length >= _maxQueuedVerifications) {
        // Memory stays bounded. Beyond this queue, reconcile recent rooms with
        // the existing bounded REST fallback; this is not lossless unbounded
        // delivery, and never bypasses room/message REST verification.
        _diagnose(
            'Incoming message verification queue full; reconciling recent rooms');
        startRestFallback(session.api);
        return;
      }
      final work = _NotificationVerification(eventMessage, eventRoom);
      session.queued[key] = work;
      return work.completed.future;
    }
    await _verifyEvent(session, eventMessage, eventRoom, key);
  }

  void _drainVerifications(_NotificationSession session) {
    while (identical(_session, session) &&
        session.working < _maxVerifications &&
        session.queued.isNotEmpty) {
      final key = session.queued.keys.first;
      final work = session.queued.remove(key)!;
      unawaited(_verifyEvent(session, work.message, work.room, key).then(
          (_) => work.completed.complete(),
          onError: (Object error, StackTrace stack) =>
              work.completed.completeError(error, stack)));
    }
  }

  Future<void> _verifyEvent(_NotificationSession session,
      _Resource eventMessage, _Resource eventRoom, String key) async {
    session.inflight.add(key);
    session.working++;
    var handled = false;
    bool active() => identical(_session, session);
    try {
      if (await platform.getPermission().timeout(_timeout) !=
              NotificationPermission.granted ||
          !active()) {
        return;
      }
      final me = await (session.identity ??= _identityFor(session));
      final ownId = me['id'];
      if (!active() || _resource(ownId, 'PEOPLE')?.cluster == null) return;
      // Raw UUIDs have no region. Ask REST to resolve them; do not infer a room
      // cluster from getMe (PEOPLE IDs use US even for non-US conversations).
      final room = await session.api.getRoom(eventRoom.id).timeout(_timeout);
      if (!active() || !_validRoom(room, eventRoom.id)) return;
      final canonicalRoom = _resource(room['id'], 'ROOM')!;
      if (_blocked(canonicalRoom.id)) return;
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
      final deliveryKey = session.accountUid == null
          ? null
          : '${session.accountUid}/${session.notificationEpoch}/$key';
      // An unverified/missing sender is not proof that the message is incoming.
      if (sender == null || sender.uuid == own.uuid) {
        handled = sender != null;
        return;
      }
      // Both live events and the REST fallback reach this validated message
      // read. Only the message's creation time is suitable for retirement.
      final createdAt = isDesktopMessageAlertTarget &&
              defaultTargetPlatform == TargetPlatform.linux &&
              deliveryKey != null
          ? _webexCreatedAt(message['created'])
          : null;
      if (_isVisible(canonicalRoom.id)) {
        if (deliveryKey != null) {
          await _rememberVisibleAlert(deliveryKey, createdAt: createdAt);
        }
        handled = true;
        return;
      }
      String? name;
      final reader = session.api;
      if (reader is WebexNotificationLabelReader) {
        final saved = session.senderNames[sender.uuid];
        if (saved != null &&
            _clock().isBefore(saved.$2)) {
          name = saved.$1;
        } else {
          try {
            name = notificationLabel(
                await (reader as WebexNotificationLabelReader)
                    .notificationSender(message['personId'] as String)
                    .timeout(const Duration(seconds: 1)));
          } catch (_) {
            // The message is verified even if directory access is unavailable.
          }
          if (!active()) return;
          if (session.senderNames.length >= 128) {
            session.senderNames.remove(session.senderNames.keys.first);
          }
          final ttl = Duration(minutes: name == null ? 1 : 15);
          session.senderNames[sender.uuid] = (name, _clock().add(ttl));
        }
      }
      final body = notificationMessageLine(message, name);
      final delivery = await _submit(
          session.accountUid != null && session.notificationEpoch != null
              ? RoutedNotificationContent(
                  deliveryKey: deliveryKey,
                  createdAt: createdAt,
                  title: notificationRoomTitle(room['title']),
                  body: body,
                  target: NotificationTapPayload(
                    roomId: canonicalRoom.id,
                    accountUid: session.accountUid!,
                    notificationEpoch: session.notificationEpoch!,
                    eventId: const Uuid().v4(),
                  ),
                  onClick: () => _clicked(canonicalRoom.id, session))
              : NotificationContent(
                  title: notificationRoomTitle(room['title']),
                  body: body,
                  onClick: () => _clicked(canonicalRoom.id, session)),
          session,
          deliveryKey: deliveryKey,
          visibleRoom: canonicalRoom.id,
          accountId: ownId as String,
          onSuppressed: () => handled = true);
      handled = handled || delivery == NotificationDelivery.submitted;
    } catch (_) {
      // REST, permission, transport, and platform failures must not break the
      // Mercury stream. Retry identity on a later distinct message if it failed.
      if (active()) session.identity = null;
    } finally {
      session.working--;
      session.inflight.remove(key);
      if (handled) session.seen.add(key);
      if (session.seen.length > 256) session.seen.remove(session.seen.first);
      _drainVerifications(session);
    }
  }

  Future<NotificationDelivery> _submit(
      NotificationContent content, _NotificationSession? session,
      {String? visibleRoom,
      String? accountId,
      String? deliveryKey,
      VoidCallback? onSuppressed,
      bool test = false}) {
    final clock = appDebugLoggingEnabled ? (Stopwatch()..start()) : null;
    void report(NotificationDelivery delivery) {
      final outcome = switch (delivery) {
        NotificationDelivery.submitted => AppDebugOutcome.submitted,
        NotificationDelivery.failed => AppDebugOutcome.failed,
        NotificationDelivery.denied => AppDebugOutcome.denied,
        NotificationDelivery.unsupported => AppDebugOutcome.unsupported,
        NotificationDelivery.permissionRequired =>
          AppDebugOutcome.permissionRequired,
      };
      logAppDebug(AppDebugEvent.notificationDelivery, outcome, clock: clock);
      if (!test &&
          delivery != NotificationDelivery.submitted &&
          !kIsWeb &&
          defaultTargetPlatform == TargetPlatform.android) {
        logAndroidNotification('messages', {'result': delivery.name});
      }
    }

    final result = _platformWork.then((_) async {
      if (!identical(_session, session) || (session == null && !test)) {
        return NotificationDelivery.failed;
      }
      if (visibleRoom != null && _blocked(visibleRoom)) {
        return NotificationDelivery.failed;
      }
      if (visibleRoom != null &&
          (_isVisible(visibleRoom) ||
              (accountId != null &&
                  !(preferences?.effectiveEnabled(accountId, visibleRoom) ??
                      true)))) {
        if (deliveryKey != null && _isVisible(visibleRoom)) {
          await _rememberVisibleAlert(deliveryKey,
              createdAt: content is RoutedNotificationContent
                  ? content.createdAt
                  : null);
        }
        onSuppressed?.call();
        logAppDebug(
            AppDebugEvent.notificationDelivery, AppDebugOutcome.suppressed,
            clock: clock);
        return NotificationDelivery.failed;
      }
      try {
        final delivery = await platform.show(content).timeout(_timeout);
        report(delivery);
        if (delivery == NotificationDelivery.failed) {
          _diagnose('Notification submission failed');
        }
        return delivery;
      } catch (_) {
        report(NotificationDelivery.failed);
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
      final permission = await platform.requestPermission().timeout(_timeout);
      if (permission == NotificationPermission.granted) onPermissionGranted?.call();
      return permission;
    } catch (_) {
      _diagnose('Notification permission request failed');
      return NotificationPermission.unsupported;

    }
  }

  Future<NotificationDelivery> sendTest() async {
    final session = _session;
    NotificationDelivery delivery;
    try {
      final permission = await platform.getPermission().timeout(_timeout);
      delivery = switch (permission) {
        NotificationPermission.denied => NotificationDelivery.denied,
        NotificationPermission.unsupported => NotificationDelivery.unsupported,
        NotificationPermission.notRequested => NotificationDelivery.permissionRequired,
        NotificationPermission.granted => await _submit(
            const NotificationContent(
                title: 'WebexLite test notification',
                body: 'Notifications are enabled for this app.'),
            session, test: true),
      };
    } catch (_) {
      _diagnose('Notification permission check failed');
      delivery = NotificationDelivery.failed;
    }
    if (!kIsWeb && defaultTargetPlatform == TargetPlatform.android) {
      logAndroidNotification('test', {'result': delivery.name});
    }
    return delivery;
  }
}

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
