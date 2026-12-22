import '../accounts/account_model.dart';

Future<void> prepareAndroidAlertStartup(AccountRecord? account) async {}
Future<void> suspendAndroidAlertStartup() async {}
Future<void> clearAndroidDisplayedChat() async {}

void publishAndroidAlertAccount(
  AccountRecord? account,
  Map<String, Object> preferences,
) {}
void initializeAndroidAlerts(void Function(Map<String, String?>) onTap) {}
Future<int?> reserveAndroidAlert(String key) async => null;
Future<void> runMessageAlertWorker() async {}

Future<void> rememberVisibleAndroidAlert(String key) async {}
