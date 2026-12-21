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

/// Account publication owns this binding. No timer or dispose callback writes
/// storage: every accepted mutation reaches Hive before the caller returns.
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
    if (error != null)
      throw StateError('An accepted draft could not be persisted');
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
  bool get isCurrent => identical(_owner._lease, this) && _box.isOpen;

  Stream<StoredMessageDraft?> watch(DraftTarget target) => _cleared.stream
      .where((key) => key == target.key)
      .map((_) => read(target));

  StoredMessageDraft? read(DraftTarget target) {
    if (!isCurrent) return null;
    final value = _box.get(target.key);
    if (value is! Map ||
        value['version'] != 1 ||
        value['revision'] is! String ||
        value['snapshot'] is! Map) return null;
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
    if (snapshot['text'] is! String)
      throw const FormatException('Invalid draft');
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
    _owner._track(_box.put(
        target.key, {'version': 1, 'revision': revision, 'snapshot': copy}));
    return revision;
  }

  bool clearIfRevision(DraftTarget target, String revision) {
    if (!isCurrent || read(target)?.revision != revision) return false;
    _owner._track(_box.delete(target.key));
    _cleared.add(target.key);
    return true;
  }
}
