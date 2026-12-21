import 'package:hive_ce/hive.dart';

import 'automatic_database_recovery.dart';
import 'database_capacity.dart';
import 'hive_capacity_stub.dart'
    if (dart.library.io) 'hive_capacity_native.dart';

final _wrapped = Expando<BoxBase<dynamic>>();

Box<dynamic> guardEagerBox(Box<dynamic> box) =>
    (_wrapped[box] ??= ProtectedDatabaseBox(box,
        byteLimit: box.name == 'settings'
            ? 64 * 1024 * 1024
            : activeDatabaseByteLimit)) as Box<dynamic>;

BoxBase<dynamic> guardHiveBox(BoxBase<dynamic> box) {
  if (box is _ProtectedOperations) return box;
  if (box is Box<dynamic>) return guardEagerBox(box);
  return _wrapped[box] ??= _ProtectedLazyBox(box as LazyBox<dynamic>);
}

/// Restore must be able to re-admit both the replacement and the rollback
/// before clearing any native Hive box.
void preflightHiveReplacement(
    BoxBase<dynamic> box, Map<dynamic, dynamic> values) {
  if (box is _ProtectedOperations) box._capacity?.checkReplacement(values);
}

Future<void> preflightHiveTransaction(
    BoxBase<dynamic> box, List<Map<dynamic, dynamic>> frames,
    {int tombstoneBytes = 0}) async {
  if (box is _ProtectedOperations) {
    await box._capacity?.preflightSequence(frames, tombstoneBytes);
  }
}

abstract class _ProtectedOperations implements BoxBase<dynamic> {
  _ProtectedOperations(this._box, int? limit, int? compactAt)
      : _capacity = limit == null
            ? null
            : HiveCapacity(_box, limit: limit, compactAt: compactAt);

  final BoxBase<dynamic> _box;
  final HiveCapacity? _capacity;

  T _read<T>(T Function() operation) {
    databaseRecovery?.checkAccess();
    try {
      return operation();
    } catch (error) {
      reportDatabaseIoFailure(error);
      rethrow;
    }
  }

  Future<T> _write<T>(Future<T> Function() operation,
      {Map<dynamic, dynamic> Function()? values,
      Iterable<dynamic> Function()? deletions}) async {
    databaseRecovery?.checkAccess();
    try {
      final capacity = _capacity;
      if (capacity == null) return await operation();
      return await capacity.run(() {
        databaseRecovery?.checkAccess();
        return operation();
      }, values: values, deletions: deletions);
    } catch (error) {
      reportDatabaseIoFailure(error);
      rethrow;
    }
  }

  @override
  String get name => _box.name;
  @override
  String? get path => _box.path;
  @override
  bool get isOpen => _box.isOpen;
  @override
  bool get lazy => _box.lazy;
  @override
  Iterable<dynamic> get keys => _read(() => _box.keys);
  @override
  int get length => _read(() => _box.length);
  @override
  bool get isEmpty => length == 0;
  @override
  bool get isNotEmpty => !isEmpty;
  @override
  dynamic keyAt(int index) => _read(() => _box.keyAt(index));
  @override
  bool containsKey(dynamic key) => _read(() => _box.containsKey(key));
  @override
  Stream<BoxEvent> watch({dynamic key}) => _read(() => _box.watch(key: key));
  @override
  Future<void> put(dynamic key, dynamic value) =>
      _write(() => _box.put(key, value), values: () => {key: value});
  @override
  Future<void> putAt(int index, dynamic value) {
    final key = keyAt(index);
    return put(key, value);
  }

  @override
  Future<void> putAll(Map<dynamic, dynamic> entries) =>
      _write(() => _box.putAll(entries), values: () => entries);
  @override
  Future<int> add(dynamic value) =>
      _write(() => _box.add(value), values: () => {0: value});
  @override
  Future<Iterable<int>> addAll(Iterable<dynamic> values) {
    final batch = values.toList();
    return _write(() => _box.addAll(batch), values: () => batch.asMap());
  }

  @override
  Future<void> delete(dynamic key) =>
      _write(() => _box.delete(key), deletions: () => [key]);
  @override
  Future<void> deleteAt(int index) => delete(keyAt(index));
  @override
  Future<void> deleteAll(Iterable<dynamic> keys) {
    final batch = keys.toList();
    return _write(() => _box.deleteAll(batch), deletions: () => batch);
  }

  @override
  Future<void> compact() => _write(_box.compact);
  @override
  Future<int> clear() => _write(_box.clear);
  @override
  Future<void> close() => _write(_box.close);
  @override
  Future<void> deleteFromDisk() => _write(_box.deleteFromDisk);
  @override
  Future<void> flush() => _write(_box.flush);
}

class ProtectedDatabaseBox extends _ProtectedOperations
    implements Box<dynamic> {
  ProtectedDatabaseBox(this._eager, {int? byteLimit, int? compactAt})
      : super(_eager, byteLimit, compactAt);

  final Box<dynamic> _eager;

  @override
  Iterable<dynamic> get values => _read(() => _eager.values);
  @override
  dynamic get(dynamic key, {dynamic defaultValue}) =>
      _read(() => _eager.get(key, defaultValue: defaultValue));
  @override
  dynamic getAt(int index) => _read(() => _eager.getAt(index));
  @override
  Map<dynamic, dynamic> toMap() => _read(_eager.toMap);
  @override
  Iterable<dynamic> valuesBetween({dynamic startKey, dynamic endKey}) =>
      _read(() => _eager.valuesBetween(startKey: startKey, endKey: endKey));
}

class _ProtectedLazyBox extends _ProtectedOperations
    implements LazyBox<dynamic> {
  _ProtectedLazyBox(this._lazy) : super(_lazy, activeDatabaseByteLimit, null);

  final LazyBox<dynamic> _lazy;

  @override
  Future<dynamic> get(dynamic key, {dynamic defaultValue}) async {
    try {
      return await _read(() => _lazy.get(key, defaultValue: defaultValue));
    } catch (error) {
      reportDatabaseIoFailure(error);
      rethrow;
    }
  }

  @override
  Future<dynamic> getAt(int index) => get(keyAt(index));
}
