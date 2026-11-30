import 'package:hive_ce/hive.dart';
import 'account_model.dart';

class AccountBoxes {
  AccountBoxes(Map<String, Box<dynamic>> boxes)
      : boxes = Map.unmodifiable(boxes);
  final Map<String, Box<dynamic>> boxes;
  Box<dynamic> get preferences => boxes['preferences']!;
}

class AccountStorage {
  AccountStorage({Future<Box<dynamic>> Function(String)? openBox})
      : _openBox = openBox ?? ((name) => Hive.openBox<dynamic>(name));
  final Future<Box<dynamic>> Function(String) _openBox;
  static const logicalNames = <String>{
    'preferences',
    'currentuser',
    'block',
    'people',
    'search',
    'rooms',
    'messages',
    'meetings',
    'calls',
    'favorites',
    'webexlite'
  };
  static String namespace(String uid, String logicalName) {
    validateAccountUid(uid);
    if (!logicalNames.contains(logicalName)) {
      throw const FormatException('Unknown account store');
    }
    return 'acct_${uid.replaceAll('-', '')}_$logicalName';
  }

  static Map<String, String> namesFor(String uid) => {
        for (final logical in logicalNames) logical: namespace(uid, logical),
      };
  Future<AccountBoxes> open(String uid) async {
    final names = namesFor(uid);
    final result = <String, Box<dynamic>>{};
    for (final entry in names.entries) {
      result[entry.key] = await _openBox(entry.value);
    }
    return AccountBoxes(result);
  }
}
