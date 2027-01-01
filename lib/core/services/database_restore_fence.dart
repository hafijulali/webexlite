import 'package:hive_ce/hive.dart';
import '../accounts/account_model.dart';

/// Device-only recovery authority. Never include this box in a portable backup.
class DatabaseRestoreFence {
  DatabaseRestoreFence(this.box);
  final Box<dynamic> box;
  static const boxName = 'restore_control';
  static const pendingKey = 'pending';
  bool get isPending => box.get(pendingKey) != null;
  Set<String> _validate(dynamic marker) {
    if (marker is! Map ||
        marker.length != 2 ||
        !marker.containsKey('schemaVersion') ||
        !marker.containsKey('uids') ||
        marker['schemaVersion'] is! int ||
        marker['schemaVersion'] != 1 ||
        marker['uids'] is! List) {
      throw const FormatException('Invalid restore recovery marker.');
    }
    final uids = marker['uids'] as List;
    final result = <String>{};
    for (final uid in uids) {
      if (uid is! String || uid.length != 36 || !result.add(uid)) {
        throw const FormatException('Invalid restore recovery namespace.');
      }
      validateAccountUid(uid);
    }
    return result;
  }

  Set<String> get pendingUids {
    final marker = box.get(pendingKey);
    return marker == null ? {} : _validate(marker);
  }

  Future<void> begin(Iterable<String> uids) async {
    final marker = {'schemaVersion': 1, 'uids': uids.toList()};
    _validate(marker);
    await box.put(pendingKey, marker);
    await box.flush();
  }

  Future<void> clear() async {
    final marker = box.get(pendingKey);
    try {
      await box.delete(pendingKey);
      await box.flush();
    } catch (_) {
      // Keep the running UI fail-closed too if durable marker removal failed.
      if (marker != null) {
        try {
          await box.put(pendingKey, marker);
          await box.flush();
        } catch (_) {}
      }
      rethrow;
    }
  }
}
