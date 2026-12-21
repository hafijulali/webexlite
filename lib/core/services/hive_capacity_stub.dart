import 'package:hive_ce/hive.dart';

Future<void> guardHiveOpen(String? directory, String name) async {}

class HiveCapacity {
  HiveCapacity(BoxBase<dynamic> box, {int limit = 100000000, int? compactAt});

  Future<T> run<T>(Future<T> Function() operation,
          {Map<dynamic, dynamic> Function()? values,
          Iterable<dynamic> Function()? deletions}) =>
      operation();

  void checkReplacement(Map<dynamic, dynamic> values) {}
  Future<void> preflightSequence(
      List<Map<dynamic, dynamic>> frames, int tombstoneBytes) async {}
}
