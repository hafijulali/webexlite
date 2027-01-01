import 'package:packer/core/constants/routes.dart';

mixin RouteConstants on BaseRouteConstants {
  String sendMessagePageRoute = '/SendMessagePage';
  String roomsPageRoute = '/RoomsPage';
  String messagesPageRoute = '/MessagesPage';
  String callsPageRoute = '/CallsPage';
  String meetingsPageRoute = '/MeetingsPage';
  String editMessagePageRpute = '/EditMessagePage';
  String _currentPageRoute = BaseRouteConstants().homePageRoute;
  @override
  String get currentPageRoute => _currentPageRoute;
  @override
  set currentPageRoute(String value) => _currentPageRoute = value;
}
