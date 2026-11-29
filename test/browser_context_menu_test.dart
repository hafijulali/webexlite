import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:webexlite/main.dart' show configureContextMenus;

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  final calls = <String>[];
  setUp(() {
    calls.clear();
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(SystemChannels.contextMenu, (call) async {
      calls.add(call.method);
      return null;
    });
  });
  tearDown(() async {
    if (kIsWeb) await BrowserContextMenu.enableContextMenu();
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(SystemChannels.contextMenu, null);
  });

  test('app context menus disable the competing browser menu', () async {
    await configureContextMenus();
    expect(BrowserContextMenu.enabled, isFalse);
    await configureContextMenus();
    expect(BrowserContextMenu.enabled, isFalse);
    expect(calls, ['disableContextMenu', 'disableContextMenu']);
  }, skip: !kIsWeb);

  test('native startup does not invoke the web-only menu API', () async {
    await configureContextMenus();
    expect(calls, isEmpty);
  }, skip: kIsWeb);
}
