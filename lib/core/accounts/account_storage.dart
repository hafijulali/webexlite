import 'package:hive_ce/hive.dart';
import '../services/history_storage.dart';
import 'account_model.dart';

class AccountBoxes {
  AccountBoxes(Map<String, Box<dynamic>> boxes)
      : boxes = Map.unmodifiable(boxes);
  final Map<String, Box<dynamic>> boxes;
  Box<dynamic> get preferences => boxes['preferences']!;
}

class AccountStorage {
  AccountStorage({
    Future<Box<dynamic>> Function(String)? openBox,
    this.historyStorage,
  }) : _openBox = openBox ?? ((name) => Hive.openBox<dynamic>(name));
  final Future<Box<dynamic>> Function(String) _openBox;
  final HistoryStorage? historyStorage;
  static const historyNames = {'messages', 'calls', 'meetings', 'webexlite'};
  static const teamsCacheName = 'teams';
  static const roomsInboxName = 'rooms_inbox';
  static const legacyMetadataNames = {'people', 'search', 'rooms'};
  static const deferredNames = {...historyNames, ...legacyMetadataNames};
  static const logicalNames = <String>{
    'preferences',
    'currentuser',
    'block',
    'people',
    'search',
    'rooms',
    'messages',
    'drafts',
    'meetings',
    'calls',
    'favorites',
    'webexlite'
  };
  static String namespace(String uid, String logicalName) {
    validateAccountUid(uid);
    if (!logicalNames.contains(logicalName) &&
        logicalName != roomsInboxName &&
        logicalName != teamsCacheName) {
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
      if (historyStorage == null || !deferredNames.contains(entry.key)) {
        result[entry.key] = await _openBox(entry.value);
      }
    }
    return AccountBoxes(result);
  }

  Future<Map<String, BoxBase<dynamic>>> openAll(String uid) async {
    final stores = <String, BoxBase<dynamic>>{...(await open(uid)).boxes};
    final history = historyStorage;
    if (history != null) {
      for (final logical in deferredNames) {
        stores[logical] = await history.openLogical(namespace(uid, logical),
            legacyMetadata: legacyMetadataNames.contains(logical));
      }
    }
    return stores;
  }
}
