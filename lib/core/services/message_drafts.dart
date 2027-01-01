import 'dart:async';
import 'dart:convert';

import 'package:collection/collection.dart';
import 'package:hive_ce/hive.dart';
import 'package:uuid/uuid.dart';

import '../accounts/account_storage.dart';

final messageDrafts = MessageDrafts();

class DraftTarget {
  const DraftTarget(this.roomId, {this.parentId});
  final String roomId;
  final String? parentId;
  String get key =>
      jsonEncode([roomId, parentId?.isEmpty == true ? null : parentId]);
}

class StoredMessageDraft {
  const StoredMessageDraft(this.revision, this.snapshot);
  final String revision;
  final Map<String, dynamic> snapshot;
}

/// Account publication owns this binding. Accepted mutations are queued to
/// storage in call order, and the lease exposes them before the queue drains.
class MessageDrafts {
  DraftLease? _lease;
  final _pending = <Future<void>>{};
  Object? _writeError;

  DraftLease bind({required String accountUid, required Box<dynamic> box}) {
    if (box.name != AccountStorage.namespace(accountUid, 'drafts')) {
      throw ArgumentError('Draft box does not belong to this account');
    }
    if (_lease?.accountUid == accountUid && identical(_lease?._box, box)) {
      return _lease!;
    }
    detach();
    return _lease = DraftLease._(this, accountUid, box);
  }

  Set<String> get roomIds => _lease?.roomIds ?? {};
  Stream<void>? get changes => _lease?._box.watch().map((_) {});

  DraftLease? leaseFor(String accountUid, Box<dynamic> box) =>
      _lease?.accountUid == accountUid && identical(_lease?._box, box)
          ? _lease
          : null;

  /// Revoke authority synchronously, before any awaited shutdown/restore work.
  void detach() {
    final previous = _lease;
    _lease = null;
    previous?._cleared.close();
  }

  Future<void> get drain async {
    while (_pending.isNotEmpty) {
      await Future.wait(_pending.toList());
    }
    final error = _writeError;
    _writeError = null;
    if (error != null) {
      throw StateError('An accepted draft could not be persisted');
    }
  }

  void _track(Future<void> write) {
    late Future<void> tracked;
    tracked =
        write.then<void>((_) {}, onError: (Object error, StackTrace stack) {
      _writeError = error;
    }).whenComplete(() => _pending.remove(tracked));
    _pending.add(tracked);
  }
}

class DraftLease {
  DraftLease._(this._owner, this.accountUid, this._box);
  final MessageDrafts _owner;
  final String accountUid;
  final Box<dynamic> _box;
  final _cleared = StreamController<String>.broadcast();
  final _pendingMutations = <String, _DraftMutation>{};
  bool get isCurrent => identical(_owner._lease, this) && _box.isOpen;

  Set<String> get roomIds {
    if (!isCurrent) return {};
    final rooms = <String>{};
    for (final key
        in {..._box.keys, ..._pendingMutations.keys}.whereType<String>()) {
      try {
        final target = jsonDecode(key);
        if (target case [final String room, final String? parent]) {
          final draft = read(DraftTarget(room, parentId: parent));
          if ((draft?.snapshot['text'] as String?)?.trim().isNotEmpty == true) {
            rooms.add(room);
          }
        }
      } on FormatException {
        continue;
      }
    }
    return rooms;
  }

  Stream<StoredMessageDraft?> watch(DraftTarget target) => _cleared.stream
      .where((key) => key == target.key)
      .map((_) => read(target));

  StoredMessageDraft? read(DraftTarget target) {
    if (!isCurrent) return null;
    final key = target.key;
    final mutation = _pendingMutations[key];
    final value = mutation == null ? _box.get(key) : mutation.value;
    if (value is! Map ||
        value['version'] != 1 ||
        value['revision'] is! String ||
        value['snapshot'] is! Map) {
      return null;
    }
    final snapshot = value['snapshot'] as Map;
    if (snapshot['text'] is! String) return null;
    try {
      return StoredMessageDraft(value['revision'] as String,
          Map<String, dynamic>.from(jsonDecode(jsonEncode(snapshot)) as Map));
    } catch (_) {
      return null;
    }
  }

  String? write(DraftTarget target, Map<String, dynamic> snapshot) {
    if (!isCurrent || target.roomId.isEmpty) return null;
    if (snapshot['text'] is! String) {
      throw const FormatException('Invalid draft');
    }
    final copy = jsonDecode(jsonEncode(snapshot)) as Map;
    final previous = read(target);
    // Caret/focus/composing notifications do not create new unsent content.
    // Preserve that metadata on disk without fencing a confirmed send of the
    // same text and explicitly selected mention identities.
    final sameContent = previous != null &&
        const DeepCollectionEquality().equals(
            [previous.snapshot['text'], previous.snapshot['mentions'] ?? []],
            [copy['text'], copy['mentions'] ?? []]);
    final revision = sameContent ? previous.revision : const Uuid().v4();
    _mutate(target.key, {'version': 1, 'revision': revision, 'snapshot': copy});
    return revision;
  }

  bool clearIfRevision(DraftTarget target, String revision) {
    if (!isCurrent || read(target)?.revision != revision) return false;
    _mutate(target.key, null);
    return true;
  }

  void _mutate(String key, Map<String, dynamic>? value) {
    final mutation = _DraftMutation(value);
    _pendingMutations[key] = mutation;

    Future<void> persist() async {
      try {
        if (value == null) {
          // A protected box can defer deletion until its write queue is free.
          // Publish once deletion succeeds; readers may already have a newer
          // accepted draft queued behind it.
          await _box.delete(key);
          if (isCurrent) _cleared.add(key);
        } else {
          await _box.put(key, value);
        }
      } finally {
        if (identical(_pendingMutations[key], mutation)) {
          _pendingMutations.remove(key);
        }
      }
    }

    _owner._track(persist());
  }
}

class _DraftMutation {
  _DraftMutation(this.value);
  final Map<String, dynamic>? value;
}
