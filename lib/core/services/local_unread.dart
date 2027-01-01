import 'dart:async';
import 'dart:convert';

import 'package:dio/dio.dart';
import 'package:cryptography/dart.dart' show DartSha256;
import 'package:collection/collection.dart';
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
        databaseRestoreNeedsRecovery,
        isRoomBlocked;
import 'mercury_events.dart';
import 'android_message_alerts.dart';
import 'important_updates_interval.dart';
import 'webex_rest_transport.dart';
import 'unread_room_snapshots.dart';

/// Local exact message-version reads. Never writes Webex read receipts.
/// Room activity invalidates a snapshot; only verified messages establish unread.
class LocalUnread extends ChangeNotifier {
  LocalUnread(
      {required WebexApis api,
      Box<dynamic>? settings,
      UnreadRoomSnapshots? snapshots})
      : _api = api,
        _settings = settings,
        _snapshots = snapshots,
        _generation = currentAccountGeneration {
    final coordinator = accountCoordinator;
    final owner = coordinator?.currentContext;
    if (owner != null &&
        coordinator?.activeUid == owner.uid &&
        owner.account.uid == owner.uid &&
        identical(owner.api, _api) &&
        identical(owner.storage.boxes['preferences'], _settings) &&
        owner.account.userId.trim().isNotEmpty &&
        _active) {
      _personId = owner.account.userId;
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
  final UnreadRoomSnapshots? _snapshots;
  final _detailReads = <String, Future<void>>{};
  final _unsaved = <String, String>{};
  final _retrying = <String>{};
  final int _generation;
  final WebexApis? _publishedApi = activeWebexApi.value;
  final _rooms = <String, _RoomRead>{};
  final _missingRooms = <String>{};
  Map? _legacySnapshot;
  bool _lookedUpLegacy = false;
  final _pending = <String, ({String id, String? lastActivity})>{};
  final _sessionVerified = <String>{};
  final _forced = <String>{};
  final _favoriteReads = <String,
      ({
    CancelToken cancel,
    bool Function(String) allowed,
    DateTime Function() clock,
    void Function(String) onRequest
  })>{};
  DateTime? _messageRetryUntil;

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
  String get _legacyKey => 'local-unread-v1:$_personId';
  late final String _roomKeyPrefix =
      'local-unread-v2:${_encodeId(_personId!)}:';

  // Hive limits string keys to 255 bytes. Webex IDs may already be encoded.
  static String _encodeId(String id) =>
      base64UrlEncode(const DartSha256().hashSync(utf8.encode(id)).bytes);

  String _roomKey(String roomId) => '$_roomKeyPrefix${_encodeId(roomId)}';

  String _metadataKey(String roomId) =>
      '${UnreadRoomSnapshots.metadataPrefix}${_encodeId(_personId!)}:${_encodeId(roomId)}';

  String _warningKey(String roomId) =>
      'local-unread-unsaved-v1:${_encodeId(_personId!)}:${_encodeId(roomId)}';

  String? persistenceWarning(String roomId) {
    if (_snapshots == null || !_active || _personId == null) return null;
    try {
      final issue = _unsaved[roomId] ?? _settings?.get(_warningKey(roomId));
      return switch (issue) {
        'limit' => 'Unread changes exceed the local storage limit. '
            'Reopening may show the last saved state.',
        'unavailable' => 'Unread changes could not be saved. '
            'Reopening may show the last saved state.',
        _ => null,
      };
    } catch (_) {
      return null;
    }
  }

  Future<void> retryPersistence(String roomId) async {
    if (persistenceWarning(roomId) == null || !_retrying.add(roomId)) return;
    try {
      if (_unsaved.containsKey(roomId)) {
        await _persist(roomId);
      } else {
        await observeRoomActivity(
            [(id: roomId, lastActivity: _room(roomId)?.activity)],
            force: true);
      }
    } finally {
      _retrying.remove(roomId);
    }
  }

  Map? _savedHeader(String roomId) {
    if (_snapshots == null || !_active || _personId == null) return null;
    try {
      final raw = _settings?.get(_metadataKey(roomId));
      return UnreadRoomSnapshots.isHeader(raw, roomId) ? raw as Map : null;
    } catch (_) {
      return null;
    }
  }

  bool hasUnread(String roomId) {
    if (!_active || _personId == null || isRoomBlocked(roomId)) return false;
    final cached = _rooms[roomId];
    if (cached != null) return cached.hasUnread;
    final header = _savedHeader(roomId);
    if (header != null) {
      return _room(roomId, header: header)?.hasUnread ??
          (header['hasUnread'] == true);
    }
    return _room(roomId)?.hasUnread ?? false;
  }

  List<Message> unreadMessages(String roomId) {
    if (!_active || _personId == null || isRoomBlocked(roomId)) return const [];
    final targets = _room(roomId)?.unread;
    if (targets == null || targets.isEmpty) return const [];
    final messages = <Message>[];
    targets.removeWhere((_, target) {
      if (!target.hasPayload) return false;
      final message = target.message;
      if (message == null) return true;
      messages.add(message);
      return false;
    });
    messages.sort((a, b) {
      final comparison = _version(a).compareTo(_version(b));
      return comparison != 0 ? comparison : a.id.compareTo(b.id);
    });
    return List.unmodifiable(messages);
  }

  /// Ordered version references. A preview model is decoded when a list row
  /// requests that entry, after the selected room's payload is loaded.
  Iterable<Message?> unreadPreviews(String roomId) {
    if (isRoomBlocked(roomId)) return const [];
    final targets = _room(roomId)?.unread;
    if (targets == null) return const [];
    final order = targets.entries
        .where((entry) => entry.value.hasPayload)
        .toList(growable: false)
      ..sort((a, b) {
        final version = a.value.version.compareTo(b.value.version);
        return version != 0 ? version : a.key.compareTo(b.key);
      });
    return order.map((entry) => entry.value.message);
  }

  /// Load previews only when the unread picker requests this room.
  Future<void> prepareUnreadMessages(String roomId) async {
    final room = _room(roomId);
    if (room != null) await _readDetails(roomId, room);
  }

  Future<void> _readDetails(String roomId, _RoomRead room) async {
    final snapshots = _snapshots;
    final settings = _settings;
    if (snapshots == null ||
        settings == null ||
        !_active ||
        !room.unread.values.any((target) => !target.hasPayload)) {
      return;
    }
    final running = _detailReads[roomId];
    if (running != null) {
      await running;
      return;
    }
    final header = _savedHeader(roomId);
    if (header == null) return;
    final task = _mergeDetails(snapshots, settings, roomId, header);
    _detailReads[roomId] = task;
    try {
      await task;
    } finally {
      _detailReads.remove(roomId);
    }
  }

  Future<void> _mergeDetails(UnreadRoomSnapshots snapshots,
      Box<dynamic> settings, String roomId, Map header) async {
    try {
      final saved =
          await snapshots.read(settings.name, _metadataKey(roomId), header);
      if (!_active) return;
      final current = _rooms[roomId];
      if (current == null) return;

      void merge(dynamic value) {
        if (value is! Map || value['roomId'] != roomId) return;
        final restored = _RoomRead.restore(value, roomId, _personId!);
        if (restored == null) return;
        for (final entry in restored.unread.entries) {
          final pending = current.unread[entry.key];
          // Older inline payloads may supply a preview only for the same
          // message version. They never override newer exact read state.
          if (pending != null &&
              !pending.hasPayload &&
              pending.version == entry.value.version) {
            current.unread[entry.key] = entry.value;
          }
        }
      }

      merge(saved);
      if (current.unread.values.any((target) => !target.hasPayload)) {
        merge(settings.get(_roomKey(roomId)));
      }
    } catch (_) {
      // An unavailable preview must not mark any exact version as read.
    }
  }

  static int _version(Message message) =>
      (message.updated ?? message.created)!.toUtc().microsecondsSinceEpoch;

  void _observeVerified(_RoomRead room, Iterable<Message> messages,
      {required bool baseline}) {
    for (final message in messages) {
      final version = _version(message);
      final seen = room.seen[message.id] ?? room.unread[message.id]?.version;
      if (seen != null && seen >= version) continue;
      room.seen.remove(message.id);
      room.seen[message.id] = version;
      if (!baseline &&
          message.personId != _personId &&
          (seen != null || version > room.checked)) {
        room.unread[message.id] = _UnreadTarget.observed(message);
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
    // A room queued for reconciliation can still have a saved exact baseline.
    // Read only the one room targeted by the event.
    for (final roomId in _rooms.keys.followedBy(_pending.keys)) {
      final messageId = mercuryMessageIdForRoom(frame, roomId);
      if (messageId == null || _room(roomId) == null) continue;
      final work = '$roomId/$messageId';
      if (!_eventWork.add(work)) {
        _eventAgain.add(work);
        return;
      }
      try {
        final raw = await _api
            .getMessage(messageId, roomId: roomId)
            .timeout(const Duration(seconds: 20));
        if (!_active) return;
        final message = Message.fromJson(raw);
        if (message.id != messageId ||
            message.roomId != roomId ||
            message.created == null ||
            message.personId?.isNotEmpty != true ||
            message.personId == _personId) {
          return;
        }
        final current = _rooms[roomId];
        if (current == null) return;
        _observeVerified(current, [message], baseline: false);
        notifyListeners();
        await _persist(roomId);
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
      if (_active) notifyListeners();
    } catch (_) {/* An unknown legacy identity cannot read another account. */}
  }

  _RoomRead? _room(String roomId, {Map? header}) {
    if (!_active || _personId == null || roomId.isEmpty) return null;
    final cached = _rooms[roomId];
    final settings = _settings;
    if (cached != null || settings == null || _missingRooms.contains(roomId)) {
      return cached;
    }
    try {
      header ??= _savedHeader(roomId);
      if (header != null) {
        final exact = header['exact'];
        if (exact is! Map) return null;
        final restored =
            _RoomRead.restore(exact, roomId, _personId!, exact: true);
        if (restored == null || restored.hasUnread != header['hasUnread']) {
          return null;
        }
        _rooms[roomId] = restored;
        return restored;
      }
      final saved = settings.get(_roomKey(roomId));
      if (saved is Map && saved['roomId'] == roomId) {
        final restored = _RoomRead.restore(saved, roomId, _personId!);
        if (restored != null) {
          _rooms[roomId] = restored;
          return restored;
        }
      }

      if (!_lookedUpLegacy) {
        _lookedUpLegacy = true;
        final legacy = settings.get(_legacyKey);
        // Preserve the original snapshot. Current room records take precedence
        // over it, and merely showing a badge cannot rewrite offline data.
        if (legacy is Map) _legacySnapshot = legacy;
      }
      final legacy = _legacySnapshot?[roomId];
      if (legacy is Map) {
        final restored = _RoomRead.restore(legacy, roomId, _personId!);
        if (restored != null) {
          _rooms[roomId] = restored;
          return restored;
        }
      }
    } catch (_) {/* Closed/unavailable storage must not break messaging. */}
    _missingRooms.add(roomId);
    return null;
  }

  Future<void> observeRooms(Iterable<Room> rooms, {bool force = false}) =>
      observeRoomActivity(
        rooms.map((room) => (id: room.id, lastActivity: room.lastActivity)),
        force: force,
      );

  Future<void> observeRoomActivity(
      Iterable<({String id, String? lastActivity})> rooms,
      {bool force = false}) async {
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

  Future<void> pollFavorites(
    Iterable<({String id, String? lastActivity})> rooms,
    CancelToken cancel,
    bool Function(String) allowed, {
    required DateTime Function() clock,
    required void Function(String) onRequest,
  }) async {
    if (!_active || _personId == null || _api is! WebexSearchReader) return;
    for (final room in rooms) {
      if (!allowed(room.id) || _pending.containsKey(room.id)) continue;
      _favoriteReads[room.id] = (
        cancel: cancel,
        allowed: allowed,
        clock: clock,
        onRequest: onRequest
      );
      _pending[room.id] = room;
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
        final favorite = _favoriteReads.remove(room.id);
        final force = _forced.remove(room.id) || favorite != null;
        if (isRoomBlocked(room.id) ||
            (favorite != null && !favorite.allowed(room.id))) {
          continue;
        }
        // Consuming an invalidation makes the old same-hint verification
        // insufficient. Only a complete successful scan may cache it again;
        // failures remain eligible for a later ordinary reconciliation pass.
        if (force) {
          _sessionVerified.remove(room.id);
        }
        final previous = _room(room.id);
        if (previous == null && _savedHeader(room.id) != null) {
          // A committed but unreadable header cannot be replaced by a fresh
          // baseline that would silently acknowledge pending versions.
          if (force) _forced.add(room.id);
          continue;
        }
        if (previous != null &&
            !force &&
            previous.recovery == null &&
            _sessionVerified.contains(room.id) &&
            (previous.activity == room.lastActivity ||
                _older(room.lastActivity, previous.activity))) {
          continue;
        }
        final verified = await _verify(room,
            force: force,
            cancel: favorite?.cancel,
            allowed: favorite?.allowed,
            onFavoriteRequest: favorite?.onRequest,
            clock: favorite?.clock ?? DateTime.now);
        if (force && favorite == null && !verified && _active) {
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

  Future<bool> _verify(({String id, String? lastActivity}) room,
      {required bool force,
      CancelToken? cancel,
      bool Function(String)? allowed,
      void Function(String)? onFavoriteRequest,
      required DateTime Function() clock}) async {
    bool eligible() =>
        _active && !isRoomBlocked(room.id) && (allowed?.call(room.id) ?? true);
    if (!eligible()) return false;
    final owner = accountCoordinator?.currentContext;
    final accountKey = owner != null && identical(owner.api, _api)
        ? '${owner.uid}/${owner.account.notificationEpoch}'
        : null;
    final now = clock();
    final nativeDelay =
        accountKey == null ? 0 : await androidFavoritesBackoff(accountKey);
    final deferred = _messageRetryUntil;
    if (!eligible() ||
        nativeDelay > now.millisecondsSinceEpoch ||
        (deferred != null && deferred.isAfter(now))) {
      return false;
    }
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
      final maxPages = cancel == null ? 10 : 2;
      for (var page = 0; page < maxPages && eligible(); page++) {
        final probing = probeHead && page == 0;
        final boundary = probing ? null : before;
        final List<dynamic>? items;
        final bool hasMore;
        if (cancel != null) {
          onFavoriteRequest?.call(room.id);
          final response = await (_api as WebexSearchReader).searchPage(
            'messages',
            '',
            roomId: room.id,
            before: boundary == null ? null : DateTime.parse(boundary),
            cancelToken: cancel,
          );
          items = response.rows;
          hasMore = response.next != null || items.length == 50;
        } else {
          final response = await _api.getMessages(
              roomId: room.id, max: 100, before: boundary);
          final rows = response['items'];
          items = rows is List ? rows : null;
          hasMore = (items?.length ?? 0) >= 100;
        }
        if (!eligible()) return false;
        if (items == null) return false;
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
        if (previous == null || !hasMore || oldest <= previous.checked) {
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
      if (!eligible()) return false;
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
      await _persist(room.id);
      return _active;
    } on DioException catch (error) {
      final status = error.response?.statusCode;
      if (eligible() && (status == 429 || status == 503)) {
        final until = webexRetryDeadline(
            error.response?.headers.value('retry-after'), clock());
        _messageRetryUntil = until;
        cancel?.cancel();
        if (accountKey != null) {
          await androidFavoritesBackoff(accountKey,
              until: until.millisecondsSinceEpoch);
        }
      } else if (cancel != null && error.response == null) {
        // Stop this Favorites batch on transport failure.
        cancel.cancel();
      }
      return false;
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
    final previous = _room(roomId);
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
      if (pending != null && pending.version <= version) {
        previous.unread.remove(message.id);
        changed = true;
      }
    }
    if (!changed) return;
    notifyListeners();
    unawaited(_persist(roomId));
  }

  /// A deliberate room-level action needs only the currently verified versions.
  void markRoomRead(String roomId) {
    final room = _room(roomId);
    if (room == null || room.unread.isEmpty) return;
    for (final entry in room.unread.entries) {
      if ((room.seen[entry.key] ?? -1) < entry.value.version) {
        room.seen[entry.key] = entry.value.version;
      }
    }
    room.unread.clear();
    notifyListeners();
    unawaited(_persist(roomId));
  }

  Future<void> _persist(String roomId) {
    final settings = _settings;
    if (!_active || _personId == null || settings == null) {
      return Future.value();
    }
    return _writes = _writes.then((_) async {
      if (!_active) return;
      try {
        final written = await _writeRoom(settings, roomId);
        if (written &&
            _active &&
            (_unsaved.containsKey(roomId) || _retrying.contains(roomId))) {
          await _recordPersistenceIssue(settings, roomId, null);
        }
      } catch (error) {
        if (_snapshots != null && _active) {
          await _recordPersistenceIssue(settings, roomId,
              error is UnreadSnapshotLimit ? 'limit' : 'unavailable');
        }
      }
    });
  }

  Future<void> _recordPersistenceIssue(
      Box<dynamic> settings, String roomId, String? issue) async {
    final previous = persistenceWarning(roomId);
    if (issue == null) {
      _unsaved.remove(roomId);
    } else {
      _unsaved[roomId] = issue;
    }
    try {
      final key = _warningKey(roomId);
      if (settings.get(key) != issue) {
        if (issue == null) {
          await settings.delete(key);
        } else {
          await settings.put(key, issue);
        }
        await settings.flush();
      }
    } catch (_) {
      // Even if the status journal is unavailable, keep the warning in session.
    }
    if (_active && previous != persistenceWarning(roomId)) notifyListeners();
  }

  Future<bool> _writeRoom(Box<dynamic> settings, String roomId) async {
    final snapshots = _snapshots;
    if (snapshots != null) {
      final before = _rooms[roomId];
      if (before == null) return false;
      final key = _metadataKey(roomId);
      final exact = before.toExactJson();
      if (const DeepCollectionEquality()
          .equals(_savedHeader(roomId)?['exact'], exact)) {
        return false;
      }
      if (await snapshots.updateExact(settings, key, exact,
          isCurrent: () => _active)) {
        return true;
      }
      if (!_active) return false;
      await _readDetails(roomId, before);
      if (!_active) return false;
      final current = _rooms[roomId];
      if (current == null) return false;
      if (current.unread.values.any((target) => !target.hasPayload)) {
        throw StateError('Exact unread previews are unavailable.');
      }
      final latest = current.toExactJson();
      await snapshots.publish(
          settings, key, {'roomId': roomId, ...current.toJson()},
          hasUnread: current.hasUnread,
          exact: latest,
          isCurrent: () => _active);
      if (!_active) return false;
      if (!const DeepCollectionEquality()
          .equals(_savedHeader(roomId)?['exact'], latest)) {
        throw StateError('Unread snapshot was not committed.');
      }
      return true;
    }
    final key = _roomKey(roomId);
    final value = {'roomId': roomId, ..._rooms[roomId]!.toJson()};
    if (const DeepCollectionEquality().equals(settings.get(key), value)) {
      return false;
    }
    await settings.put(key, value);
    return true;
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
      Map<String, _UnreadTarget>? unread,
      Map<String, int>? seen,
      Map? saved,
      String? roomId,
      String? personId})
      : _saved = saved,
        _roomId = roomId,
        _personId = personId,
        _unread = unread,
        _seen = seen;
  final Map? _saved;
  final String? _roomId;
  final String? _personId;
  Map<String, _UnreadTarget>? _unread;
  final Map<String, int>? _seen;
  late final bool _hasSavedUnread = _savedUnread.isNotEmpty;
  bool get hasUnread => _unread?.isNotEmpty ?? _hasSavedUnread;
  Map<String, _UnreadTarget> get unread =>
      _unread ??= Map.fromEntries(_savedUnread);
  late final Map<String, int> seen = _seen ?? _restoreSeen(_saved?['seen']);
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
  Iterable<MapEntry<String, _UnreadTarget>> get _savedUnread sync* {
    final saved = _saved?['unread'];
    if (saved is! Map) return;
    for (final entry in saved.entries) {
      final id = entry.key;
      final json = entry.value;
      if (id is! String ||
          json is! Map ||
          json['id'] != id ||
          json['roomId'] != _roomId ||
          json['roomType'] is! String) {
        continue;
      }
      final person = json['personId'];
      if (person is! String || person.isEmpty || person == _personId) continue;
      final created = _UnreadTarget._time(json['created']);
      if (created == null) continue;
      final version = _UnreadTarget._time(json['updated']) ?? created;
      yield MapEntry(id, _UnreadTarget.saved(json, version));
    }
  }

  static Map<String, int> _restoreSeen(dynamic saved) {
    final seen = <String, int>{};
    if (saved is Map) {
      for (final entry in saved.entries) {
        if (entry.key is String && entry.value is int) {
          seen[entry.key as String] = entry.value as int;
        }
      }
    }
    return seen;
  }

  Map<String, dynamic> toExactJson() => {
        'activity': activity,
        'checked': checked,
        'incoming': incoming,
        'read': read,
        'version': 2,
        'targets': unread.map((id, target) => MapEntry(id, target.version)),
        'seen': Map<String, int>.from(seen),
        if (recovery != null) 'recovery': recovery!.toJson(),
      };

  static _RoomRead? restore(Map value, String roomId, String personId,
      {bool exact = false}) {
    if (value['checked'] is! int ||
        value['incoming'] is! int ||
        value['read'] is! int ||
        (value['activity'] != null && value['activity'] is! String)) {
      return null;
    }
    final versions = exact ? _restoreSeen(value['targets']) : null;
    if (versions != null &&
        (value['targets'] is! Map ||
            versions.length != (value['targets'] as Map).length ||
            value['seen'] is! Map)) {
      return null;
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
        unread: versions?.map(
            (id, version) => MapEntry(id, _UnreadTarget.reference(version))),
        saved: value,
        roomId: roomId,
        personId: personId);
  }
}

class _UnreadTarget {
  _UnreadTarget.reference(this.version)
      : _json = null,
        _observed = null;

  _UnreadTarget.saved(this._json, this.version) : _observed = null;
  _UnreadTarget.observed(Message message)
      : _observed = message,
        _json = null,
        version = LocalUnread._version(message);

  final Map? _json;
  final Message? _observed;
  final int version;
  bool get hasPayload => _observed != null || _json != null;
  late final Message? message = _observed ?? (hasPayload ? _decode() : null);

  static int? _time(dynamic value) =>
      value is String ? DateTime.tryParse(value)?.microsecondsSinceEpoch : null;

  Message? _decode() {
    try {
      return Message.fromJson(Map<String, dynamic>.from(_json!));
    } catch (_) {
      return null;
    }
  }

  Map toJson() => _json ?? _observed!.toJson();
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
