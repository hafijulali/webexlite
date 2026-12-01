import 'dart:async';

import 'package:flutter/foundation.dart';
import 'package:hive_ce/hive.dart';
import 'package:webexapis/routes/messages/model.dart';
import 'package:webexapis/routes/rooms/model.dart';
import 'package:webexapis/webexapis.dart';

import '../../init.dart'
    show
        currentAccountGeneration,
        accountCoordinator,
        activeWebexApi,
        databaseRestoreInProgress,
        databaseRestoreNeedsRecovery;
import 'mercury_events.dart';

/// Local exact message-version reads. Never writes Webex read receipts.
/// Room activity invalidates a snapshot; only verified messages establish unread.
class LocalUnread extends ChangeNotifier {
  LocalUnread({required WebexApis api, Box<dynamic>? settings})
      : _api = api,
        _settings = settings,
        _generation = currentAccountGeneration {
    final coordinator = accountCoordinator;
    final owner = coordinator?.currentContext;
    if (owner != null &&
        coordinator?.legacyMode == false &&
        coordinator?.activeUid == owner.uid &&
        owner.account.uid == owner.uid &&
        identical(owner.api, _api) &&
        identical(owner.storage.boxes['preferences'], _settings) &&
        owner.account.userId.trim().isNotEmpty &&
        _active) {
      _personId = owner.account.userId;
      _restore();
      _identity = Future.value();
    }
    try {
      _events = _api.mercuryMessages.listen((frame) {
        unawaited(_observeEvent(frame));
      }, onError: (Object _) {});
    } catch (_) {/* REST reconciliation remains available without Mercury. */}
  }

  final WebexApis _api;
  final Box<dynamic>? _settings;
  final int _generation;
  final WebexApis? _publishedApi = activeWebexApi.value;
  final _rooms = <String, _RoomRead>{};
  final _pending = <String, Room>{};
  final _sessionVerified = <String>{};
  final _forced = <String>{};
  Future<void>? _identity;
  Future<void>? _draining;
  Future<void> _writes = Future.value();
  String? _personId;
  bool _disposed = false;
  StreamSubscription<Map<String, dynamic>>? _events;
  final _eventWork = <String>{};
  final _eventAgain = <String>{};

  bool get _active =>
      !_disposed &&
      _generation == currentAccountGeneration &&
      identical(_publishedApi, activeWebexApi.value) &&
      (_publishedApi == null || identical(_publishedApi, _api)) &&
      !databaseRestoreInProgress.value &&
      !databaseRestoreNeedsRecovery;
  String get _key => 'local-unread-v1:$_personId';

  bool hasUnread(String roomId) {
    if (!_active || _personId == null) return false;
    final room = _rooms[roomId];
    return room != null && room.unread.isNotEmpty;
  }

  List<Message> unreadMessages(String roomId) {
    if (!_active || _personId == null) return const [];
    final messages = _rooms[roomId]?.unread.values.toList() ?? <Message>[];
    messages.sort((a, b) {
      final comparison = _version(a).compareTo(_version(b));
      return comparison != 0 ? comparison : a.id.compareTo(b.id);
    });
    return List.unmodifiable(messages);
  }

  static int _version(Message message) =>
      (message.updated ?? message.created)!.toUtc().microsecondsSinceEpoch;

  void _observeVerified(_RoomRead room, Iterable<Message> messages,
      {required bool baseline}) {
    for (final message in messages) {
      final version = _version(message);
      final seen = room.seen[message.id] ??
          (room.unread[message.id] == null
              ? null
              : _version(room.unread[message.id]!));
      if (seen != null && seen >= version) continue;
      room.seen.remove(message.id);
      room.seen[message.id] = version;
      if (!baseline &&
          message.personId != _personId &&
          (seen != null || version > room.checked)) {
        room.unread[message.id] = message;
      }
    }
    // Pending snapshots are never evicted. Only the duplicate-version cache is
    // bounded; old versions below the completed scan ceiling stay historical.
    while (room.seen.length > 2000) {
      final removable = room.seen.entries.where((entry) =>
          entry.value <= room.checked && !room.unread.containsKey(entry.key));
      if (removable.isEmpty) break;
      room.seen.remove(removable.first.key);
    }
  }

  Future<void> _observeEvent(Map<String, dynamic> frame) async {
    if (!_active || _personId == null) return;
    for (final entry in _rooms.entries.toList()) {
      final messageId = mercuryMessageIdForRoom(frame, entry.key);
      if (messageId == null) continue;
      final work = '${entry.key}/$messageId';
      if (!_eventWork.add(work)) {
        _eventAgain.add(work);
        return;
      }
      try {
        final raw = await _api
            .getMessage(messageId, roomId: entry.key)
            .timeout(const Duration(seconds: 20));
        if (!_active) return;
        final message = Message.fromJson(raw);
        if (message.id != messageId ||
            message.roomId != entry.key ||
            message.created == null ||
            message.personId?.isNotEmpty != true ||
            message.personId == _personId) {
          return;
        }
        final current = _rooms[entry.key];
        if (current == null) return;
        _observeVerified(current, [message], baseline: false);
        notifyListeners();
        await _persist();
      } catch (_) {
        /* Failed verification cannot manufacture unread state. */
      } finally {
        _eventWork.remove(work);
        if (_eventAgain.remove(work) && _active) {
          unawaited(_observeEvent(frame));
        }
      }
      return;
    }
  }

  Future<void> _identify() async {
    try {
      final me = await _api.getMe();
      if (!_active) return;
      final id = me['id'];
      if (id is! String || id.trim().isEmpty) return;
      _personId = id;
      _restore();
      if (_active) notifyListeners();
    } catch (_) {/* An unknown legacy identity cannot read another account. */}
  }

  void _restore() {
    if (!_active || _personId == null) return;
    try {
      final saved = _settings?.get(_key);
      if (saved is Map) {
        for (final entry in saved.entries) {
          if (entry.key is String && entry.value is Map) {
            final value = _RoomRead.restore(entry.value as Map);
            if (value != null) {
              value.unread.removeWhere((_, message) =>
                  message.roomId != entry.key || message.personId == _personId);
              _rooms[entry.key as String] = value;
            }
          }
        }
      }
    } catch (_) {/* Closed/unavailable storage must not break messaging. */}
  }

  Future<void> observeRooms(Iterable<Room> rooms, {bool force = false}) async {
    if (!_active) return;
    await (_identity ??= _identify());
    if (!_active || _personId == null) {
      if (_active) _identity = null;
      return;
    }
    for (final room in rooms) {
      if (room.id.isEmpty) continue;
      if (force) _forced.add(room.id);
      final previous = _pending[room.id];
      // Older room-list responses may arrive after a newer invalidation.
      if (previous == null ||
          !_older(room.lastActivity, previous.lastActivity)) {
        _pending[room.id] = room;
      }
    }
    await (_draining ??= _drain());
  }

  static bool _older(String? a, String? b) {
    final first = DateTime.tryParse(a ?? '');
    final second = DateTime.tryParse(b ?? '');
    return first != null && second != null && first.isBefore(second);
  }

  Future<void> _drain() async {
    // Assign the shared future before even an all-cached drain can finish.
    await Future<void>.value();
    // A single finite queue coalesces room-list bursts without polling or an
    // unbounded fan-out of REST requests. Newer hints remain queued in flight.
    try {
      while (_active && _pending.isNotEmpty) {
        final room = _pending.values.first;
        _pending.remove(room.id);
        final force = _forced.remove(room.id);
        // Consuming an invalidation makes the old same-hint verification
        // insufficient. Only a complete successful scan may cache it again;
        // failures remain eligible for a later ordinary reconciliation pass.
        if (force) {
          _sessionVerified.remove(room.id);
        }
        final previous = _rooms[room.id];
        if (previous != null &&
            !force &&
            previous.recovery == null &&
            _sessionVerified.contains(room.id) &&
            (previous.activity == room.lastActivity ||
                _older(room.lastActivity, previous.activity))) {
          continue;
        }
        final verified = await _verify(room, force: force);
        if (force && !verified && _active) {
          // Keep the head-probe intent, not just cache eligibility: an older
          // recovery cursor cannot cover a failed same-hint head probe. Do not
          // requeue the room here; a later observation provides the retry.
          _forced.add(room.id);
        }
      }
    } finally {
      _draining = null;
    }
  }

  Future<bool> _verify(Room room, {required bool force}) async {
    final previous = _rooms[room.id];
    final recovery = previous?.recovery;
    final startsAtHead = recovery?.before == null;
    final activity = startsAtHead ? room.lastActivity : recovery!.activity;
    var newest = recovery?.newest ?? previous?.checked ?? 0;
    var incoming = previous?.incoming ?? 0;
    var before = recovery?.before;
    var headActivity = startsAtHead ? activity : recovery!.headActivity;
    var rescanHead = recovery?.rescanHead ?? false;
    final probeHead = !startsAtHead &&
        (force ||
            (room.lastActivity != headActivity &&
                !_older(room.lastActivity, headActivity)));
    var complete = false;
    final observed = <Message>[];
    try {
      // Persist the cursor when the budget is reached. A later ordinary refresh
      // continues the old scan instead of repeating its first thousand messages.
      // A newer hint probes the current head without skipping an unscanned gap.
      for (var page = 0; page < 10 && _active; page++) {
        final probing = probeHead && page == 0;
        final response = await _api.getMessages(
            roomId: room.id, max: 100, before: probing ? null : before);
        if (!_active) return false;
        final items = response['items'];
        if (items is! List) return false;
        final messages = items.map((raw) {
          final message =
              Message.fromJson(Map<String, dynamic>.from(raw as Map));
          if (message.id.isEmpty ||
              message.roomId != room.id ||
              message.created == null ||
              message.personId?.isNotEmpty != true) {
            throw const FormatException('Unverified message identity or time');
          }
          return message;
        }).toList();
        observed.addAll(messages);
        var oldest = 0;
        for (final message in messages) {
          final time = message.created!.toUtc().microsecondsSinceEpoch;
          if (!probing && time > newest) newest = time;
          if (oldest == 0 || time < oldest) oldest = time;
          if (message.personId != _personId &&
              time > incoming &&
              (previous == null || time > previous.checked)) {
            incoming = time;
          }
        }
        if (probing) {
          headActivity = room.lastActivity;
          rescanHead = true;
          if (incoming > previous!.incoming) break;
          continue;
        }
        if (previous == null ||
            items.length < 100 ||
            oldest <= previous.checked) {
          complete = true;
          break;
        }
        final next = DateTime.fromMicrosecondsSinceEpoch(oldest, isUtc: true)
            .toIso8601String();
        if (before == next) break;
        before = next;
        // The dot can be published immediately; remaining history stays queued
        // as a durable continuation, never as a completed newer watermark.
        if (incoming > previous.incoming) break;
      }
      if (!_active) return false;
      final current = _rooms[room.id];
      // A head probe does not cover the gap above the old scan ceiling. Keep a
      // durable head rescan even when a saved favorite's activity never changes.
      final nextRecovery = complete
          ? (rescanHead
              ? _Recovery(
                  activity: headActivity,
                  before: null,
                  newest: newest,
                  headActivity: headActivity)
              : null)
          : (before == null
              ? null
              : _Recovery(
                  activity: activity,
                  before: before,
                  newest: newest,
                  headActivity: headActivity,
                  rescanHead: rescanHead));
      final next = _RoomRead(
          activity: complete ? activity : previous?.activity,
          checked: complete ? newest : previous?.checked ?? 0,
          incoming: incoming,
          read: current?.read ?? incoming,
          recovery: nextRecovery,
          unread: current?.unread,
          seen: current?.seen);
      // Compare to the old completed ceiling, not the newly advanced one.
      final prior = _RoomRead(
          activity: next.activity,
          checked: previous?.checked ?? 0,
          incoming: previous?.incoming ?? 0,
          read: current?.read ?? incoming,
          unread: next.unread,
          seen: next.seen);
      _observeVerified(prior, observed, baseline: previous == null);
      _rooms[room.id] = next;
      if (complete && nextRecovery == null) _sessionVerified.add(room.id);
      notifyListeners();
      await _persist();
      return _active;
    } catch (_) {
      // Keep the old hint and forced head intent for a later observation.
      return false;
    }
  }

  /// Read only visible versions (and older revisions of those same IDs).
  /// Navigation may verify a newer revision than the pending snapshot; a stale
  /// visible revision must never clear a more recently verified pending edit.
  void acknowledgeRendered(String roomId, Iterable<Message> messages) {
    if (!_active || _personId == null) return;
    final previous = _rooms[roomId];
    if (previous == null) return;
    var changed = false;
    for (final message in messages) {
      if (message.roomId != roomId || message.created == null) continue;
      final version = _version(message);
      if (version > (previous.seen[message.id] ?? -1)) {
        previous.seen[message.id] = version;
        changed = true;
      }
      final pending = previous.unread[message.id];
      if (pending != null && _version(pending) <= version) {
        previous.unread.remove(message.id);
        changed = true;
      }
    }
    if (!changed) return;
    notifyListeners();
    unawaited(_persist());
  }

  Future<void> _persist() {
    if (!_active || _personId == null) return Future.value();
    final key = _key;
    final snapshot = _rooms.map((id, room) => MapEntry(id, room.toJson()));
    return _writes = _writes.then((_) async {
      if (!_active) return;
      try {
        await _settings?.put(key, snapshot);
      } catch (_) {
        /* Local unread works in memory if persistence is unavailable. */
      }
    });
  }

  @override
  void dispose() {
    if (_disposed) return;
    _disposed = true;
    unawaited(_events?.cancel());
    _pending.clear();
    super.dispose();
  }
}

class _RoomRead {
  _RoomRead(
      {required this.activity,
      required this.checked,
      required this.incoming,
      required this.read,
      this.recovery,
      Map<String, Message>? unread,
      Map<String, int>? seen})
      : unread = unread ?? {},
        seen = seen ?? {};
  final Map<String, Message> unread;
  final Map<String, int> seen;
  final String? activity;
  final int checked;
  final int incoming;
  final int read;
  final _Recovery? recovery;
  Map<String, dynamic> toJson() => {
        'activity': activity,
        'checked': checked,
        'incoming': incoming,
        'read': read,
        'version': 2,
        'unread': unread.map((id, message) => MapEntry(id, message.toJson())),
        'seen': Map<String, int>.from(seen),
        if (recovery != null) 'recovery': recovery!.toJson(),
      };
  static _RoomRead? restore(Map value) {
    if (value['checked'] is! int ||
        value['incoming'] is! int ||
        value['read'] is! int ||
        (value['activity'] != null && value['activity'] is! String)) {
      return null;
    }
    final unread = <String, Message>{};
    final seen = <String, int>{};
    final savedUnread = value['unread'];
    if (savedUnread is Map) {
      for (final entry in savedUnread.entries) {
        try {
          final message =
              Message.fromJson(Map<String, dynamic>.from(entry.value as Map));
          if (message.id == entry.key &&
              message.created != null &&
              message.personId?.isNotEmpty == true) {
            unread[message.id] = message;
          }
        } catch (_) {/* Ignore invalid individual stored entries. */}
      }
    }
    final savedSeen = value['seen'];
    if (savedSeen is Map) {
      for (final entry in savedSeen.entries) {
        if (entry.key is String && entry.value is int) {
          seen[entry.key as String] = entry.value as int;
        }
      }
    }
    return _RoomRead(
        activity: value['activity'] as String?,
        // Legacy max-read state has no exact targets. Re-scan its unread gap
        // rather than treating the previous completed ceiling as seen IDs.
        checked: value['version'] != 2 &&
                (value['incoming'] as int) > (value['read'] as int)
            ? value['read'] as int
            : value['checked'] as int,
        incoming: value['incoming'] as int,
        read: value['read'] as int,
        recovery: _Recovery.restore(value['recovery']),
        unread: unread,
        seen: seen);
  }
}

class _Recovery {
  const _Recovery(
      {required this.activity,
      required this.before,
      required this.newest,
      required this.headActivity,
      this.rescanHead = false});
  final String? activity;
  final String? before;
  final int newest;
  final String? headActivity;
  final bool rescanHead;
  Map<String, dynamic> toJson() => {
        'activity': activity,
        'before': before,
        'newest': newest,
        'headActivity': headActivity,
        'rescanHead': rescanHead,
      };
  static _Recovery? restore(dynamic value) {
    if (value is! Map ||
        (value['before'] != null &&
            (value['before'] is! String ||
                DateTime.tryParse(value['before'] as String) == null)) ||
        value['newest'] is! int ||
        (value['activity'] != null && value['activity'] is! String) ||
        (value['headActivity'] != null && value['headActivity'] is! String)) {
      return null;
    }
    return _Recovery(
        activity: value['activity'] as String?,
        before: value['before'] as String?,
        newest: value['newest'] as int,
        headActivity: value['headActivity'] as String?,
        rescanHead: value['rescanHead'] == true);
  }
}
