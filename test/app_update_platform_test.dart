import 'dart:io';
import 'package:dio/dio.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:flutter/services.dart';
import 'package:webexlite/core/services/app_update_contract.dart';
import 'package:webexlite/core/services/app_update_platform_native.dart';

class _Adapter implements HttpClientAdapter {
  _Adapter(this.respond);
  final ResponseBody Function(RequestOptions) respond;
  int calls = 0;
  @override
  Future<ResponseBody> fetch(RequestOptions options,
      Stream<Uint8List>? requestStream, Future<void>? cancelFuture) async {
    calls++;
    expect(options.headers.keys.map((key) => key.toLowerCase()),
        isNot(contains('authorization')));
    expect(options.followRedirects, isFalse);
    return respond(options);
  }

  @override
  void close({bool force = false}) {}
}

AppReleaseAsset _asset({String? url, String? hash, int size = 3}) =>
    AppReleaseAsset(
        version: '9.0.0',
        name: 'update.apk',
        uri: Uri.parse(url ??
            'https://github.com/hafijulali/webexlite/releases/download/v9.0.0/update.apk'),
        releaseUri: Uri.parse(
            'https://github.com/hafijulali/webexlite/releases/tag/v9.0.0'),
        size: size,
        sha256: hash ??
            'ba7816bf8f01cfea414140de5dae2223b00361a396177a9cb410ff61f20015ad',
        assetId: 42);

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  late Directory temporary;
  late _Adapter adapter;
  late NativeAppUpdatePlatform platform;
  setUp(() async {
    temporary = await Directory.systemTemp.createTemp('webexlite-update-test-');
    adapter = _Adapter((_) => ResponseBody.fromString('abc', 200));
    platform = NativeAppUpdatePlatform(
        platformName: 'linux',
        cpuName: 'x64',
        dio: Dio()..httpClientAdapter = adapter,
        temporaryDirectory: () async => temporary,
        revealFile: (_, __) async {});
  });
  tearDown(() async => temporary.delete(recursive: true));

  test('verified download is unique, bounded and revealed only after reverify',
      () async {
    final first = await platform.download(_asset(), onProgress: (_, __) {});
    final second = await platform.download(_asset(), onProgress: (_, __) {});
    expect(first.path, isNot(second.path));
    expect(await File(first.path).readAsString(), 'abc');
    expect(await platform.handoff(_asset(), first),
        AppUpdateHandoff.downloadRevealed);
    await File(first.path).writeAsString('bad');
    await expectLater(platform.handoff(_asset(), first), throwsStateError);
  });
  test('untrusted initial URL never reaches transport', () async {
    await expectLater(
        platform.download(_asset(url: 'https://evil.test/update.apk'),
            onProgress: (_, __) {}),
        throwsStateError);
    expect(adapter.calls, 0);
  });
  test('redirect target is validated before another request', () async {
    adapter = _Adapter((_) => ResponseBody.fromString('', 302, headers: {
          'location': ['https://evil.test/private?secret=value']
        }));
    platform = NativeAppUpdatePlatform(
        platformName: 'linux',
        dio: Dio()..httpClientAdapter = adapter,
        temporaryDirectory: () async => temporary);
    await expectLater(
        platform.download(_asset(), onProgress: (_, __) {}), throwsStateError);
    expect(adapter.calls, 1);
    expect(
        await temporary
            .list(recursive: true)
            .where((file) => file is File)
            .length,
        0);
  });
  test('hash and exact size failures leave no partial files', () async {
    for (final asset in [
      _asset(hash: '0' * 64),
      _asset(size: 2),
      _asset(size: 4)
    ]) {
      await expectLater(
          platform.download(asset, onProgress: (_, __) {}), throwsStateError);
      expect(
          await temporary
              .list(recursive: true)
              .where((file) => file is File)
              .length,
          0);
    }
  });
  test('cancel from progress callback cleans only owned partial', () async {
    final unrelated =
        await File('${temporary.path}/keep').writeAsString('keep');
    await expectLater(
        platform.download(_asset(), onProgress: (_, __) {
          platform.cancelDownload();
        }),
        throwsStateError);
    expect(await unrelated.readAsString(), 'keep');
    expect(
        await temporary
            .list(recursive: true)
            .where((entry) => entry.path.endsWith('.part'))
            .length,
        0);
  });
  test('non Android platforms never claim automatic installation', () {
    expect(platform.canInstall, isFalse);
    expect(platform.actionLabel, 'Show downloaded update');
    expect(platform.cpu, 'x64');
  });
  test('Android updater is restricted to cache files and identity validation',
      () {
    final source = File(
            'android/app/src/main/kotlin/dev/hafijul/webexlite/AppUpdateBridge.kt')
        .readAsStringSync();
    expect(source, contains('canonicalFile'));
    expect(source, contains('getPackageArchiveInfo'));
    expect(source, contains('apkContentsSigners'));
    expect(source, contains('canRequestPackageInstalls'));
    expect(source, contains('ACTION_VIEW'));
    expect(source, isNot(contains('clearApplicationUserData')));
  });
  test('all disallowed initial URL variants fail before transport', () async {
    for (final url in [
      'http://github.com/hafijulali/webexlite/releases/download/v9/update.apk',
      'https://github.com:444/hafijulali/webexlite/releases/download/v9/update.apk',
      'https://user:password@github.com/hafijulali/webexlite/releases/download/v9/update.apk',
      'https://github.com/other/webexlite/releases/download/v9/update.apk',
      'https://release-assets.githubusercontent.com/update.apk',
    ]) {
      await expectLater(
          platform.download(_asset(url: url), onProgress: (_, __) {}),
          throwsStateError);
    }
    expect(adapter.calls, 0);
  });
  test('trusted redirect succeeds and redirect loops stop at five', () async {
    adapter = _Adapter((options) => options.uri.host == 'github.com'
        ? ResponseBody.fromString('', 302, headers: {
            'location': [
              'https://release-assets.githubusercontent.com/asset?signature=fake'
            ]
          })
        : ResponseBody.fromString('abc', 200));
    platform = NativeAppUpdatePlatform(
        platformName: 'linux',
        dio: Dio()..httpClientAdapter = adapter,
        temporaryDirectory: () async => temporary);
    await platform.download(_asset(), onProgress: (_, __) {});
    expect(adapter.calls, 2);
    adapter = _Adapter((_) => ResponseBody.fromString('', 302, headers: {
          'location': ['https://objects.githubusercontent.com/again']
        }));
    platform = NativeAppUpdatePlatform(
        platformName: 'linux',
        dio: Dio()..httpClientAdapter = adapter,
        temporaryDirectory: () async => temporary);
    await expectLater(
        platform.download(_asset(), onProgress: (_, __) {}), throwsStateError);
    expect(adapter.calls, 6);
  });
  test('size cap rejects metadata without issuing a request', () async {
    await expectLater(
        platform.download(_asset(size: NativeAppUpdatePlatform.maxBytes + 1),
            onProgress: (_, __) {}),
        throwsStateError);
    expect(adapter.calls, 0);
    expect(await platform.handoff(null, null), AppUpdateHandoff.unsupported);
  });
  test('stored download validation rejects tamper, outside paths and symlinks',
      () async {
    final update = await platform.download(_asset(), onProgress: (_, __) {});
    expect(await platform.validateDownloaded(_asset(), update), isTrue);
    final outside =
        await File('${temporary.path}/outside.apk').writeAsString('abc');
    expect(
        await platform.validateDownloaded(
            _asset(), DownloadedAppUpdate(outside.path)),
        isFalse);
    final link = await Link('${File(update.path).parent.path}/linked.apk')
        .create(update.path);
    expect(
        await platform.validateDownloaded(
            _asset(), DownloadedAppUpdate(link.path)),
        isFalse);
    await File(update.path).writeAsString('bad');
    expect(await platform.validateDownloaded(_asset(), update), isFalse);
    expect(
        await platform.validateDownloaded(_asset(),
            const DownloadedAppUpdate('/not-present/sensitive-value')),
        isFalse);
  });
  test('Linux compressed archive preserves useful tar.gz extension', () async {
    final original = _asset();
    final asset = AppReleaseAsset(
        version: original.version,
        name: 'webexlite-linux-x64.tar.gz',
        uri: original.uri,
        releaseUri: original.releaseUri,
        size: original.size,
        sha256: original.sha256,
        assetId: original.assetId);
    final update = await platform.download(asset, onProgress: (_, __) {});
    expect(update.path, endsWith('.tar.gz'));
  });
  test(
      'Android verified handoff reports permission without launching an installer',
      () async {
    const channel = MethodChannel('webexlite/updates-test');
    var calls = 0;
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(channel, (call) async {
      calls++;
      expect(call.method, 'installVerifiedApk');
      expect((call.arguments as Map)['expectedVersion'], '9.0.0');
      return 'permissionRequired';
    });
    addTearDown(() => TestDefaultBinaryMessengerBinding
        .instance.defaultBinaryMessenger
        .setMockMethodCallHandler(channel, null));
    platform = NativeAppUpdatePlatform(
        platformName: 'android',
        dio: Dio()..httpClientAdapter = adapter,
        temporaryDirectory: () async => temporary,
        channel: channel);
    final update = await platform.download(_asset(), onProgress: (_, __) {});
    expect(await platform.handoff(_asset(), update),
        AppUpdateHandoff.permissionRequired);
    expect(calls, 1);
    await File(update.path).writeAsString('xyz');
    await expectLater(platform.handoff(_asset(), update), throwsStateError);
    expect(calls, 1);
  });
}
