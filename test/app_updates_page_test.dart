import 'package:webexlite/init.dart' as app;
import 'package:webexlite/screens/settings_page/settings_page.dart';
import 'package:package_info_plus/package_info_plus.dart';
import 'package:webexlite/core/theme/material_compat.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:webexlite/core/services/app_update_contract.dart';
import 'package:webexlite/core/services/app_update_controller.dart';
import 'package:webexlite/screens/settings_page/app_updates_page.dart';

class _Platform implements AppUpdatePlatform {
  @override
  final String platform;
  _Platform([this.platform = 'android']);
  @override
  String? get cpu => 'arm64';
  @override
  bool get canDownload => !{'ios', 'web'}.contains(platform);
  @override
  bool get canInstall => platform == 'android';
  @override
  String get actionLabel => switch (platform) {
        'android' => 'Install update',
        'ios' => 'View release',
        'web' => 'Reload deployed app',
        _ => 'Show downloaded update',
      };
  @override
  String get guidance => 'Installation requires your permission.';
  @override
  Future<void> cancelDownload() async {}
  @override
  Future<bool> validateDownloaded(
          AppReleaseAsset asset, DownloadedAppUpdate downloaded) async =>
      false;
  @override
  Future<DownloadedAppUpdate> download(AppReleaseAsset asset,
          {required void Function(int received, int total) onProgress}) async =>
      const DownloadedAppUpdate('/synthetic/update.apk');
  @override
  Future<AppUpdateHandoff> handoff(
          AppReleaseAsset? asset, DownloadedAppUpdate? downloaded) async =>
      AppUpdateHandoff.installerOpened;
}

class _Updates extends ChangeNotifier implements AppUpdateController {
  @override
  AppUpdatePlatform platform = _Platform();
  @override
  AppUpdatePhase phase = AppUpdatePhase.idle;
  @override
  AppReleaseAsset? candidate;
  @override
  DownloadedAppUpdate? downloaded;
  @override
  double? progress;
  @override
  String? status;
  @override
  bool automaticChecks = true;
  @override
  bool automaticDownloads = true;
  int checks = 0, downloads = 0, handoffs = 0, cancellations = 0;

  @override
  Future<void> initialize() async {}
  @override
  Future<void> check({bool manual = true}) async {
    checks++;
  }

  @override
  Future<void> download() async {
    downloads++;
  }

  @override
  void cancel() {
    cancellations++;
  }

  @override
  Future<AppUpdateHandoff?> handoff() async {
    handoffs++;
    return AppUpdateHandoff.permissionRequired;
  }

  @override
  Future<void> setAutomaticChecks(bool value) async {
    automaticChecks = value;
    notifyListeners();
  }

  @override
  Future<void> setAutomaticDownloads(bool value) async {
    automaticDownloads = value;
    notifyListeners();
  }

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

void main() {
  late _Updates updates;
  setUp(() => updates = _Updates());
  tearDown(() => updates.dispose());

  Future<void> mount(WidgetTester tester, {double scale = 1}) async {
    await tester.pumpWidget(MaterialApp(
      builder: (context, child) => MediaQuery(
          data: MediaQuery.of(context)
              .copyWith(textScaler: TextScaler.linear(scale)),
          child: child!),
      home: AppUpdatesPage(updates: updates),
    ));
    await tester.pump();
  }

  Future<void> tap(WidgetTester tester, String key) async {
    final finder = find.byKey(ValueKey(key));
    await tester.ensureVisible(finder);
    await tester.tap(finder);
    await tester.pumpAndSettle();
  }

  testWidgets(
      'About shows the installed version and build with update controls',
      (tester) async {
    PackageInfo.setMockInitialValues(
        appName: 'WebexLite',
        packageName: 'dev.hafijul.webexlite',
        version: '0.2.9',
        buildNumber: '4026',
        buildSignature: '');
    app.maxItems = 20;
    tester.view.physicalSize = const Size(320, 720);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);
    await tester.pumpWidget(MaterialApp(
      builder: (context, child) => MediaQuery(
          data: MediaQuery.of(context)
              .copyWith(textScaler: const TextScaler.linear(1.4)),
          child: child!),
      home: SettingsPage(updates: updates),
    ));
    expect(tester.getSize(find.text('App theme')).width, greaterThan(150));
    await tester.scrollUntilVisible(find.text('About'), 300,
        scrollable: find.byType(Scrollable).first);
    await tester.tap(find.text('About'));

    await tester.pumpAndSettle();
    expect(find.text('About'), findsOneWidget);
    expect(find.text('Installed version'), findsOneWidget);
    expect(tester.takeException(), isNull);
    expect(find.text('0.2.9 (build 4026)'), findsOneWidget);
    await tester.scrollUntilVisible(
        find.byKey(const ValueKey('updates-check')), 300,
        scrollable: find.byType(Scrollable).first);
    await tap(tester, 'updates-check');
    expect(updates.checks, 1);
  });

  testWidgets('defaults on, forwards toggles, and checks only on request',
      (tester) async {
    await mount(tester);
    expect(updates.checks, 0);
    expect(
        tester
            .widget<SwitchListTile>(
                find.byKey(const ValueKey('updates-auto-check')))
            .value,
        isTrue);
    expect(
        tester
            .widget<SwitchListTile>(
                find.byKey(const ValueKey('updates-auto-download')))
            .value,
        isTrue);
    await tap(tester, 'updates-auto-check');
    await tap(tester, 'updates-auto-download');
    expect(updates.automaticChecks, isFalse);
    expect(updates.automaticDownloads, isFalse);
    await tap(tester, 'updates-check');
    expect(updates.checks, 1);
  });

  testWidgets('available update download and error retry are explicit',
      (tester) async {
    updates.phase = AppUpdatePhase.available;
    updates.candidate = AppReleaseAsset(
      version: '99.0.0',
      name: 'synthetic.apk',
      uri: Uri.parse('https://example.invalid/synthetic.apk'),
      releaseUri: Uri.parse('https://example.invalid/release'),
      size: 10,
      sha256: 'a' * 64,
      assetId: 1,
    );
    await mount(tester);
    expect(find.textContaining('99.0.0'), findsOneWidget);
    await tap(tester, 'updates-download');
    expect(updates.downloads, 1);
    updates.phase = AppUpdatePhase.error;
    updates.status = 'Could not check for updates. Try again.';
    updates.notifyListeners();
    await tester.pump();
    expect(find.text(updates.status!), findsOneWidget);
    await tap(tester, 'updates-check');
    expect(updates.checks, 1);
  });

  testWidgets('progress is bounded and download can be cancelled',
      (tester) async {
    updates.phase = AppUpdatePhase.downloading;
    updates.progress = .5;
    await mount(tester);
    expect(
        tester
            .widget<LinearProgressIndicator>(
                find.byType(LinearProgressIndicator))
            .value,
        .5);
    expect(
        tester
            .widget<OutlinedButton>(find.byKey(const ValueKey('updates-check')))
            .onPressed,
        isNull);
    updates.progress = 1.5;
    updates.notifyListeners();
    await tester.pump();
    expect(
        tester
            .widget<LinearProgressIndicator>(
                find.byType(LinearProgressIndicator))
            .value,
        1);
    await tester.tap(find.byKey(const ValueKey('updates-cancel')));
    await tester.pump();
    expect(updates.cancellations, 1);
  });

  testWidgets('handoff requires confirmation and explains permission',
      (tester) async {
    updates.phase = AppUpdatePhase.ready;
    await mount(tester);
    await tap(tester, 'updates-handoff');
    expect(updates.handoffs, 0);
    expect(find.byType(AlertDialog), findsOneWidget);
    expect(find.textContaining('permission'), findsWidgets);
    await tester.tap(find.text('Cancel'));
    await tester.pumpAndSettle();
    expect(updates.handoffs, 0);
    await tap(tester, 'updates-handoff');
    await tester.tap(find.byKey(const ValueKey('updates-confirm-handoff')));
    await tester.pumpAndSettle();
    expect(updates.handoffs, 1);
    expect(find.textContaining('permission'), findsWidgets);
  });

  testWidgets('narrow viewport and large text wrap without overflow',
      (tester) async {
    tester.view.physicalSize = const Size(390, 844);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);
    updates.phase = AppUpdatePhase.ready;
    await mount(tester, scale: 2);
    await tester.scrollUntilVisible(
        find.byKey(const ValueKey('updates-check')), 180);
    expect(tester.takeException(), isNull);
    await tap(tester, 'updates-handoff');
    expect(find.byType(AlertDialog), findsOneWidget);
    expect(tester.takeException(), isNull);
    await tester.tap(find.text('Cancel'));
    await tester.pumpAndSettle();
  });

  for (final platform in ['web', 'ios', 'macos']) {
    testWidgets('$platform handoff has accurate confirmation without download',
        (tester) async {
      updates.platform = _Platform(platform);
      updates.phase =
          platform == 'macos' ? AppUpdatePhase.ready : AppUpdatePhase.available;
      await mount(tester);
      expect(find.byKey(const ValueKey('updates-download')), findsNothing);
      if (platform != 'macos') {
        final automaticDownload = tester.widget<SwitchListTile>(
            find.byKey(const ValueKey('updates-auto-download')));
        expect(automaticDownload.onChanged, isNull);
        expect(automaticDownload.value, isFalse);
        expect(updates.automaticDownloads, isTrue);
        expect(
            find.textContaining(
                platform == 'web' ? 'site administrator' : 'App Store'),
            findsOneWidget);
        expect(
            tester
                .widget<OutlinedButton>(
                    find.byKey(const ValueKey('updates-check')))
                .onPressed,
            isNotNull);
      }
      await tap(tester, 'updates-handoff');
      final expected = switch (platform) {
        'web' => 'Finish any unsent work first.',
        'ios' => 'This does not install an update.',
        _ => 'signing and updater support',
      };
      expect(find.textContaining(expected), findsOneWidget);
      expect(updates.handoffs, 0);
      await tester.tap(find.text('Cancel'));
      await tester.pumpAndSettle();
      expect(updates.handoffs, 0);
    });
  }
}
