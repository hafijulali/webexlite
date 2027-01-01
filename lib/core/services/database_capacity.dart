import 'dart:typed_data';

const activeDatabaseByteLimit = 100000000;
int databaseAppendReserve(int limit) =>
    limit ~/ 20 < 1024 * 1024 ? limit ~/ 20 : 1024 * 1024;

typedef DatabaseCapacityLog = void Function(String diagnostic);
DatabaseCapacityLog? onDatabaseCapacityDiagnostic;

String databaseStoreLabel(String name) {
  final logical = name.replaceFirst(RegExp(r'^acct_[a-f0-9]{32}_'), '');
  return const {
    'settings',
    'accounts',
    'restore_control',
    'preferences',
    'currentuser',
    'block',
    'favorites',
    'drafts',
    'people',
    'search',
    'rooms',
    'messages',
    'calls',
    'meetings',
    'teams',
    'webexlite',
    'rooms_inbox',
  }.contains(logical)
      ? logical
      : 'local database';
}

enum DatabaseCapacityReason {
  protectedDataWouldExceedLimit,
  activeAppendWouldExceedLimit,
  compactionCouldNotBeValidated,
  interruptedCompaction,
  atomicPublicationNeedsHeadroom,
  legacyJournalNeedsRecovery,
}

class DatabaseCapacityFailure extends FormatException {
  DatabaseCapacityFailure(
    String store,
    this.reason, {
    required this.active,
    required this.projected,
    this.live,
    this.temporary,
    this.archive,
    this.limit = activeDatabaseByteLimit,
  })  : store = databaseStoreLabel(store),
        super('Database capacity was exceeded.');

  final String store;
  final DatabaseCapacityReason reason;
  final int active;
  final int projected;
  final int? live;
  final int? temporary;
  final int? archive;
  final int limit;

  String get diagnostic => [
        'Database capacity store=$store reason=${reason.name}',
        'activeBytes=$active projectedBytes=$projected limitBytes=$limit',
        if (live != null) 'liveBytes=$live',
        if (temporary != null) 'compactionTempBytes=$temporary',
        if (archive != null) 'preservedArchiveBytes=$archive',
      ].join(' ');

  String get wire =>
      '${store == "local database" ? "other" : store}/${reason.name}'
      '/$active/$projected/${live ?? -1}/${temporary ?? -1}/${archive ?? -1}/$limit';

  static DatabaseCapacityFailure? fromWire(List<String> parts) {
    if (parts.length != 8) return null;
    final reason =
        DatabaseCapacityReason.values.where((r) => r.name == parts[1]);
    final sizes = parts.skip(2).map(int.tryParse).toList();
    if (reason.isEmpty ||
        sizes.any((size) => size == null || size < -1 || size > (1 << 40)) ||
        sizes[0]! < 0 ||
        sizes[1]! < 0 ||
        sizes[5]! <= 0) {
      return null;
    }
    int? optional(int i) => sizes[i] == -1 ? null : sizes[i];
    final failure = DatabaseCapacityFailure(parts[0], reason.first,
        active: sizes[0]!,
        projected: sizes[1]!,
        live: optional(2),
        temporary: optional(3),
        archive: optional(4),
        limit: sizes[5]!);
    return failure.wire == parts.join('/') ? failure : null;
  }

  @override
  String toString() => diagnostic;
}

Never rejectDatabaseGrowth(DatabaseCapacityFailure failure) {
  onDatabaseCapacityDiagnostic?.call(failure.diagnostic);
  throw failure;
}

class HiveAppendLimit implements Exception {
  const HiveAppendLimit(this.minimumBytes);
  final int minimumBytes;
}

/// Conservative native Hive frame count. Includes frame/key overhead and
/// reserve for a registered box cipher. App-owned boxes use builtin values.
int projectedHiveAppend(Map<dynamic, dynamic> values, int limit) {
  var bytes = 0;

  void add(int amount) {
    bytes += amount;
    if (bytes > limit) {
      throw HiveAppendLimit(bytes);
    }
  }

  void visit(dynamic value, int depth) {
    if (depth > 64) {
      throw const FormatException('Hive write exceeds its value depth budget.');
    }
    switch (value) {
      case null:
      case bool():
      case num():
      case DateTime():
      case Duration():
        add(12);
      case BigInt():
        add(8 + value.bitLength ~/ 3);
      case String():
        // UTF-8 encodes any UTF-16 code unit in at most three bytes.
        add(8 + value.length * 3);
      case Uint8List():
        add(8 + value.length);
      case List<int>() || List<double>():
        add(8 + (value as List).length * 12);
      case Map():
        add(8);
        for (final entry in value.entries) {
          visit(entry.key, depth + 1);
          visit(entry.value, depth + 1);
        }
      case List() || Set():
        add(8);
        for (final entry in value as Iterable) {
          visit(entry, depth + 1);
        }
      default:
        throw const FormatException(
            'Hive write uses an unsupported value type.');
    }
  }

  for (final entry in values.entries) {
    add(64);
    visit(entry.key, 0);
    visit(entry.value, 0);
  }
  return bytes;
}
