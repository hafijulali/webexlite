import 'package:flutter/material.dart';

/// Connects a keyed account's navigation stack to platform Back dispatch.
///
/// The surrounding builder-only MaterialApp does not own this Navigator, so its
/// WidgetsApp cannot forward system pop requests to it. Keep the observer with
/// the account subtree so account replacement and restore also remove it.
class AccountNavigator extends StatefulWidget {
  const AccountNavigator({super.key, required this.onGenerateRoute});

  final RouteFactory onGenerateRoute;

  @override
  State<AccountNavigator> createState() => _AccountNavigatorState();
}

class _AccountNavigatorState extends State<AccountNavigator>
    with WidgetsBindingObserver {
  final _navigator = GlobalKey<NavigatorState>();

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
  }

  @override
  void dispose() {
    WidgetsBinding.instance.removeObserver(this);
    super.dispose();
  }

  @override
  Future<bool> didPopRoute() =>
      _navigator.currentState?.maybePop() ?? Future<bool>.value(false);

  @override
  Widget build(BuildContext context) =>
      Navigator(key: _navigator, onGenerateRoute: widget.onGenerateRoute);
}
