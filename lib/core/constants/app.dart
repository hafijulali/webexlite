import 'package:packer/core/constants/app.dart';

mixin AppConstants on BaseAppConstants {
  @override
  String appName = 'WebexLite';
  String roomsDatabaseFileName = 'rooms';
  String messagesDatabaseFileName = 'messages';
  String meetingsDatabaseFileName = 'meetings';
  String callsDatabaseFileName = 'calls';
  String favoritesDatabaseFileName = 'favorites';
  String blockDatabaseFileName = 'block';
  String secureDatabaseFileName = 'secure';
  String appCodebase = 'https://gitlab.com/hafijulali/webexlite';
  String webexApiTokenUrl = 'https://developer.webex.com/docs/getting-started';
  @override
  double settingsTileWidgetWidth = 150;
}
