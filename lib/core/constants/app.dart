import 'package:packer/core/constants/app.dart';

mixin AppConstants on BaseAppConstants {
  String _appName = 'WebexLite';
  @override
  String get appName => _appName;
  @override
  set appName(String value) => _appName = value;
  String roomsDatabaseFileName = 'rooms';
  String messagesDatabaseFileName = 'messages';
  String meetingsDatabaseFileName = 'meetings';
  String callsDatabaseFileName = 'calls';
  String favoritesDatabaseFileName = 'favorites';
  String blockDatabaseFileName = 'block';
  String secureDatabaseFileName = 'secure';
  String appCodebase = 'https://gitlab.com/hafijulali/webexlite';
  String webexApiTokenUrl = 'https://developer.webex.com/docs/getting-started';
  double _settingsTileWidgetWidth = 150;
  @override
  double get settingsTileWidgetWidth => _settingsTileWidgetWidth;
  @override
  set settingsTileWidgetWidth(double value) => _settingsTileWidgetWidth = value;
}
