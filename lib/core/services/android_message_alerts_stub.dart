import '../accounts/account_model.dart';

Future<void> prepareAndroidAlertStartup(AccountRecord? account) async {}
Future<void> suspendAndroidAlertStartup() async {}
Future<void> clearAndroidDisplayedChat() async {}

Future<void> publishAndroidAlertAccount(
  AccountRecord? account,
  Map<String, Object> preferences, {
  List<String> favoriteIds = const [],
  int favoriteSeconds = 300,
  bool preferencesUnavailable = false,
  String? unavailableReason,
}) async {}
void initializeAndroidAlerts(void Function(Map<String, String?>) onTap) {}
Future<int?> reserveAndroidAlert(String key) async => null;
Future<void> runMessageAlertWorker() async {}

Future<void> rememberVisibleAndroidAlert(String key) async {}

Future<int> androidFavoritesBackoff(String account, {int? until}) async => 0;
