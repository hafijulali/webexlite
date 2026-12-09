import 'dart:convert';

import 'package:flutter/foundation.dart';
import 'package:webexapis/routes/messages/api.dart' show MessageThreadException;
import 'package:webexapis/routes/messages/model.dart';
import 'package:webexapis/webexapis.dart';
import '../../init.dart' show currentAccountGeneration;

class MessageThreadGroup {
  final String id;
  final Message? original;
  final List<Message> replies;
  const MessageThreadGroup(this.id, this.original, this.replies);
}

Message _newest(Message? cached, Message incoming) => cached != null &&
        (incoming.updated ?? incoming.created ?? DateTime(1970))
            .isBefore(cached.updated ?? cached.created ?? DateTime(1970))
    ? cached
    : incoming;

class MessageThreadState {
  bool expanded = false;
  bool loading = false;
  bool loadingParent = false;
  bool parentRefreshPending = false;
  bool loaded = false;
  bool retryMore = false;
  bool refreshPending = false;
  bool needsRefresh = false;
  int historyRevision = 0;
  int? chainHistoryRevision;
  String? nextLink;
  String? error;
  String? parentError;
  Message? original;
  final Map<String, Message> replies = {};
  final Set<String> consumedLinks = {};
  final Set<String> chainReplyIds = {};
  final Set<String> deletedIds = {};
  Map<String, String> historyReplies = {};
  Set<String>? authoritativeReplyIds;

  MessageThreadState copy() => MessageThreadState()
    ..loaded = loaded
    ..retryMore = retryMore
    ..needsRefresh = needsRefresh
    ..historyRevision = historyRevision
    ..chainHistoryRevision = chainHistoryRevision
    ..nextLink = nextLink
    ..error = error
    ..parentError = parentError
    ..original = original
    ..replies.addAll(replies)
    ..consumedLinks.addAll(consumedLinks)
    ..chainReplyIds.addAll(chainReplyIds)
    ..deletedIds.addAll(deletedIds)
    ..historyReplies = {...historyReplies}
    ..authoritativeReplyIds = authoritativeReplyIds?.toSet();
}

// Weak API keys prevent sharing data between clients. Generation also isolates
// sign-out/sign-in on a reused client. The LRU bounds retained data, including
// pagination/evidence metadata; oversized active threads are simply not cached.
class _ThreadSessionCache {
  final int generation;
  final entries = <String, MessageThreadState>{};
  _ThreadSessionCache(this.generation);

  int _weight(MessageThreadState state) =>
      1 +
      state.replies.length +
      state.historyReplies.length +
      state.chainReplyIds.length +
      state.deletedIds.length +
      state.consumedLinks.length +
      (state.authoritativeReplyIds?.length ?? 0);

  void put(String key, MessageThreadState state) {
    entries.remove(key);
    if (_weight(state) > 4000) return;
    entries[key] = state.copy();
    while (entries.length > 80 ||
        entries.values.fold<int>(0, (sum, entry) => sum + _weight(entry)) >
            4000) {
      entries.remove(entries.keys.first);
    }
  }
}

/// Per-room display state. Only a real parentId creates a thread; sender and
/// timestamps never establish relationships. REST reply pages are independent
/// of room history, so expanding a thread cannot consume its history cursor.
class MessageThreads extends ChangeNotifier {
  static final _sessions = Expando<_ThreadSessionCache>();
  final WebexApis api;
  final String roomId;
  final int _generation = currentAccountGeneration;
  late final _ThreadSessionCache _cache;
  final Map<String, MessageThreadState> _threads = {};
  List<Message> _messages = [];
  Set<String> _deleted = {};
  bool _disposed = false;
  bool _hasHistory = false;
  bool _expandThreads = false;
  final Set<String> _expansionInitialized = {};
  MessageThreads({required this.api, required this.roomId}) {
    var cache = _sessions[api];
    if (cache == null || cache.generation != _generation) {
      cache = _ThreadSessionCache(_generation);
      _sessions[api] = cache;
    }
    _cache = cache;
  }

  bool get _current => _generation == currentAccountGeneration;
  bool get _active => !_disposed && _current;
  String _key(String id) => '$roomId\u0000$id';

  MessageThreadState thread(String id) {
    if (!_current) return MessageThreadState();
    return _threads.putIfAbsent(id, () {
      final cached = _cache.entries.remove(_key(id));
      if (cached == null) return MessageThreadState();
      _cache.entries[_key(id)] = cached;
      return cached.copy();
    });
  }

  bool hasThread(String id) {
    if (!_current) return false;
    final state = thread(id);
    return _messages.any((m) =>
            m.parentId == id &&
            !_deleted.contains(m.id) &&
            !state.deletedIds.contains(m.id) &&
            (state.authoritativeReplyIds == null ||
                state.authoritativeReplyIds!.contains(m.id))) ||
        state.replies.values.any((m) =>
            !_deleted.contains(m.id) && !state.deletedIds.contains(m.id));
  }

  void _save(String id, MessageThreadState state) {
    if (_active) _cache.put(_key(id), state);
  }

  void updateMessages(List<Message> messages,
      {Set<String> deletedIds = const {}, bool expandThreads = false}) {
    if (!_active) return;
    if (_expandThreads != expandThreads) {
      _expandThreads = expandThreads;
      _expansionInitialized.clear();
      if (!expandThreads) {
        for (final state in _threads.values) {
          state.expanded = false;
        }
      }
    }
    _deleted = {..._deleted, ...deletedIds};
    _messages = messages
        .where((m) => m.roomId == roomId && !_deleted.contains(m.id))
        .toList();
    final evidence = <String, Map<String, String>>{};
    final historyReplies = <String, List<Message>>{};
    final historyParents = <String, Message>{};
    for (final message in _messages) {
      final parent = message.parentId;
      if (parent != null && parent.isNotEmpty) {
        (evidence[parent] ??= {})[message.id] = jsonEncode(message.toJson());
        (historyReplies[parent] ??= []).add(message);
      } else {
        historyParents[message.id] = message;
      }
    }
    final ids = {
      ..._threads.keys,
      ...evidence.keys,
      ..._messages.where((m) => m.parentId?.isNotEmpty != true).map((m) => m.id)
    };
    for (final id in ids) {
      final state = thread(id);
      state.deletedIds.addAll(_deleted.where((deleted) =>
          deleted == id ||
          state.replies.containsKey(deleted) ||
          state.historyReplies.containsKey(deleted)));
      state.replies.removeWhere((id, _) => _deleted.contains(id));
      if (_deleted.contains(id)) state.original = null;
      final nextEvidence = evidence[id] ?? <String, String>{};
      final changed = !mapEquals(state.historyReplies, nextEvidence);
      final newEvidence = nextEvidence.entries
          .any((entry) => state.historyReplies[entry.key] != entry.value);
      state.historyReplies = nextEvidence;
      final evidenceChanged = changed && (_hasHistory || newEvidence);
      if (evidenceChanged) state.historyRevision++;
      if (evidenceChanged && state.loaded) {
        state.authoritativeReplyIds = null;
        // updateMessages runs during build. Defer notifications and coalesce
        // in-flight changes through loadReplies' existing pending flag.
        if (state.expanded) {
          Future.microtask(() {
            if (_active) loadReplies(id, refresh: true);
          });
        } else {
          state.needsRefresh = true;
        }
      }
      // Room REST history is also authoritative version evidence. Retain its
      // newest content, rather than only its fingerprint, when pages change.
      for (final reply in historyReplies[id] ?? <Message>[]) {
        if (!state.deletedIds.contains(reply.id) &&
            (state.authoritativeReplyIds == null ||
                state.authoritativeReplyIds!.contains(reply.id))) {
          state.replies[reply.id] = _newest(state.replies[reply.id], reply);
        }
      }
      final parent = historyParents[id];
      if (parent != null &&
          !state.deletedIds.contains(id) &&
          (state.original != null ||
              state.replies.isNotEmpty ||
              evidence.containsKey(id))) {
        state.original = _newest(state.original, parent);
        state.parentError = null;
      }
      if (state.loaded ||
          state.original != null ||
          state.replies.isNotEmpty ||
          state.parentError != null ||
          state.error != null ||
          state.deletedIds.isNotEmpty) {
        _save(id, state);
      }
    }
    _hasHistory = true;
    if (_expandThreads) {
      for (final id in ids) {
        if (!hasThread(id) || !_expansionInitialized.add(id)) continue;
        final state = thread(id)..expanded = true;
        // Never probe ordinary parent messages. Existing reply evidence alone
        // permits the same request as manually choosing View replies.
        Future.microtask(() {
          if (_active &&
              state.expanded &&
              ((!state.loaded && state.error == null) || state.needsRefresh)) {
            loadReplies(id);
          }
        });
      }
    }
  }

  List<MessageThreadGroup> get groups {
    if (!_current) return [];
    final roots = <String, Message?>{};
    final replies = <String, Map<String, Message>>{};
    for (final message in _messages) {
      final parent = message.parentId;
      final id = parent == null || parent.isEmpty ? message.id : parent;
      roots.putIfAbsent(id, () => null);
      if (id == message.id) {
        roots[id] = message;
      } else {
        (replies[id] ??= {})[message.id] = message;
      }
    }
    return roots.entries.map((entry) {
      final state = thread(entry.key);
      final allReplies = <String, Message>{...?replies[entry.key]};
      if (state.authoritativeReplyIds != null) {
        allReplies
            .removeWhere((id, _) => !state.authoritativeReplyIds!.contains(id));
      }
      for (final remote in state.replies.values) {
        final local = allReplies[remote.id];
        if (local == null ||
            !(remote.updated ?? remote.created ?? DateTime(1970))
                .isBefore(local.updated ?? local.created ?? DateTime(1970))) {
          allReplies[remote.id] = remote;
        }
      }
      allReplies.removeWhere(
          (id, _) => _deleted.contains(id) || state.deletedIds.contains(id));
      final sorted = allReplies.values.toList()
        ..sort((a, b) {
          final date = (a.created ?? DateTime(1970))
              .compareTo(b.created ?? DateTime(1970));
          return date != 0 ? date : a.id.compareTo(b.id);
        });
      final localOriginal = entry.value;
      final original =
          _deleted.contains(entry.key) || state.deletedIds.contains(entry.key)
              ? null
              : localOriginal == null
                  ? state.original
                  : _newest(state.original, localOriginal);
      return MessageThreadGroup(entry.key, original, sorted);
    }).toList();
  }

  void _changed() {
    if (_active) notifyListeners();
  }

  Future<void> loadParent(String id, {bool refresh = false}) async {
    final state = thread(id);
    if (!_active ||
        _deleted.contains(id) ||
        state.deletedIds.contains(id) ||
        !hasThread(id)) {
      return;
    }
    if (_messages.any((m) => m.id == id)) return;
    if (state.original != null && !refresh) return;
    if (state.loadingParent) {
      if (refresh) state.parentRefreshPending = true;
      return;
    }
    state.loadingParent = true;
    state.parentError = null;
    try {
      final json = await api.getMessage(id, roomId: roomId);
      final original = Message.fromJson(json);
      if (!_active) return;
      if (original.parentId?.isNotEmpty == true) {
        throw StateError('Original message is itself a reply');
      }
      state.original = _newest(state.original, original);
      _save(id, state);
    } catch (_) {
      if (_active) {
        state.parentError = 'Original message unavailable.';
        _save(id, state);
      }
    } finally {
      state.loadingParent = false;
      _changed();
      if (_active && state.parentRefreshPending) {
        state.parentRefreshPending = false;
        loadParent(id, refresh: true);
      }
    }
  }

  Future<void> open(String id) async {
    if (!_active) return;
    final state = thread(id);
    if (!state.expanded && !hasThread(id)) return;
    state.expanded = !state.expanded;
    _changed();
    if (state.expanded &&
        ((!state.loaded && state.error == null) || state.needsRefresh)) {
      await loadReplies(id);
    }
  }

  Future<void> loadReplies(String id,
      {bool more = false, bool refresh = false}) async {
    final state = thread(id);
    if (!_active || !hasThread(id) || (more && state.nextLink == null)) return;
    if (state.loading) {
      if (refresh) state.refreshPending = true;
      return;
    }
    final cursor = more ? state.nextLink : null;
    final historyRevision = state.historyRevision;
    state.loading = true;
    state.error = null;
    state.retryMore = more;
    state.needsRefresh = false;
    _changed();
    try {
      final response = await api.getThreadMessages(
          roomId: roomId, parentId: id, nextLink: cursor);
      final replies = (response['items'] as List)
          .map((item) =>
              Message.fromJson(Map<String, dynamic>.from(item as Map)))
          .toList();
      final next = response['nextLink'] as String?;
      if (!_active) return;
      if (next != null &&
          more &&
          (next == cursor || state.consumedLinks.contains(next))) {
        throw StateError('Repeated reply pagination cursor');
      }
      if (!more) {
        state.authoritativeReplyIds = null;
        state.chainHistoryRevision = historyRevision;
        state.consumedLinks.clear();
        state.chainReplyIds.clear();
      }
      for (final reply in replies) {
        state.chainReplyIds.add(reply.id);
        if (!_deleted.contains(reply.id) &&
            !state.deletedIds.contains(reply.id)) {
          state.replies[reply.id] = _newest(state.replies[reply.id], reply);
        }
      }
      // A complete successful cursor chain is authoritative. Partial refreshes
      // retain previously loaded older replies until their pages are checked.
      final historyChanged =
          state.chainHistoryRevision != state.historyRevision;
      if (next == null && !historyChanged) {
        state.replies.removeWhere((id, _) => !state.chainReplyIds.contains(id));
        state.authoritativeReplyIds = state.chainReplyIds.toSet();
      }
      if (cursor != null) state.consumedLinks.add(cursor);
      state.nextLink = next;
      state.loaded = true;
      // A snapshot dispatched before newer history arrived cannot prove a
      // missing reply was deleted. Keep that evidence until a fresh chain.
      state.needsRefresh = historyChanged;
      _save(id, state);
    } catch (error) {
      if (_active) {
        state.error = error is MessageThreadException
            ? error.message
            : 'Replies could not be loaded. Try again.';
        _save(id, state);
      }
    } finally {
      state.loading = false;
      // Initial loads have no loaded cache for updateMessages to invalidate.
      // Queue one follow-up only for evidence that arrived during this request,
      // not merely because an older pagination chain still needs revalidation.
      if (_active &&
          state.expanded &&
          historyRevision != state.historyRevision) {
        state.refreshPending = true;
      }
      _changed();
      if (_active && state.refreshPending) {
        state.refreshPending = false;
        loadReplies(id, refresh: true);
      }
    }
  }

  void refresh() {
    for (final group in groups) {
      if (!hasThread(group.id)) continue;
      final state = thread(group.id);
      // Originals fetched outside room history have their own REST lifecycle.
      // loadParent skips roots already covered by the room-history refresh.
      if (group.original == null || state.original != null) {
        loadParent(group.id, refresh: true);
      }
      if (state.expanded) {
        loadReplies(group.id, refresh: true);
      } else if (state.loaded) {
        state.needsRefresh = true;
        _save(group.id, state);
      }
    }
  }

  @override
  void dispose() {
    if (_disposed) return;
    _disposed = true;
    super.dispose();
  }
}
