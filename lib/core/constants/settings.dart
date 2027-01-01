import 'package:packer/core/constants/settings.dart';

mixin SettingConstants on BaseSettingConstants {
  String _appThemeSettingsKey = 'AppTheme';
  @override
  String get appThemeSettingsKey => _appThemeSettingsKey;
  @override
  set appThemeSettingsKey(String value) => _appThemeSettingsKey = value;
  String _landingPageSettingsKey = 'LandingPage';
  @override
  String get landingPageSettingsKey => _landingPageSettingsKey;
  @override
  set landingPageSettingsKey(String value) => _landingPageSettingsKey = value;
  String _material3SettingsKey = 'Material3';
  @override
  String get material3SettingsKey => _material3SettingsKey;
  @override
  set material3SettingsKey(String value) => _material3SettingsKey = value;
  String _fontSizeSettingsKey = 'FontSize';
  @override
  String get fontSizeSettingsKey => _fontSizeSettingsKey;
  @override
  set fontSizeSettingsKey(String value) => _fontSizeSettingsKey = value;
  String apiKeySettingsKey = 'ApiKey';
  String secureDatabaseSettingsKey = 'SecureDatabaseKey';
  String cloudProviderSettingsKey = 'CloudProivder';
  String _usernameSettingsKey = 'Useranme';
  @override
  String get usernameSettingsKey => _usernameSettingsKey;
  @override
  set usernameSettingsKey(String value) => _usernameSettingsKey = value;
  String _isLoggedInSettingsKey = 'LoggedIn';
  @override
  String get isLoggedInSettingsKey => _isLoggedInSettingsKey;
  @override
  set isLoggedInSettingsKey(String value) => _isLoggedInSettingsKey = value;
  String tokenSettingsKey = 'Token';
  String maxItemsSettingsKey = 'MaxItems';
  String cacheExpiryTimeSettingsKey = 'CacheExpiryTime';
  String expandMessageThreadsSettingsKey = 'ExpandMessageThreads';
  String peopleDatabaseFileName = 'people';
  String searchDatabaseFileName = 'search';
  String currentUserDatabaseFileName = 'currentUser';
}
