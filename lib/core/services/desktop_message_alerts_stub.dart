import '../accounts/account_model.dart';

const isDesktopMessageAlertTarget = false;

void publishDesktopMessageAlerts(
  AccountRecord? account,
  Map<String, Object> preferences,
) {}

Future<void> rememberVisibleDesktopMessageAlert(String key,
    {int? createdAt}) async {}

Future<void> runDesktopMessageAlertWorker() async {}
