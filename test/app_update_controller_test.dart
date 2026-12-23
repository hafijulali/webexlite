import 'dart:async';
import 'dart:convert';
import 'dart:typed_data';

import 'package:dio/dio.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:webexlite/core/services/app_update_contract.dart';
import 'package:webexlite/core/services/app_update_controller.dart';

class FakePlatform implements AppUpdatePlatform {
  @override
  String platform = 'linux';
  @override
  String? cpu = 'x64';
  @override
  bool canDownload = true;
  @override
  bool get canInstall => false;
  @override
  String get actionLabel => 'Reveal download';
  @override
  String get guidance => 'Install the downloaded archive manually.';
  int downloads = 0;
  int handoffs = 0;
  Completer<DownloadedAppUpdate>? pendingDownload;
  bool validDownloaded = true;
  int validations = 0;
  @override
  Future<bool> validateDownloaded(
      AppReleaseAsset asset, DownloadedAppUpdate file) async {
    validations++;
    return validDownloaded;
  }

  @override
  Future<void> cancelDownload() async {}
  @override
  Future<DownloadedAppUpdate> download(AppReleaseAsset asset,
      {required void Function(int, int) onProgress}) async {
    downloads++;
    onProgress(asset.size, asset.size);
    if (pendingDownload != null) return pendingDownload!.future;
    return const DownloadedAppUpdate('/synthetic/update');
  }

  @override
  Future<AppUpdateHandoff> handoff(
      AppReleaseAsset? asset, DownloadedAppUpdate? downloaded) async {
    handoffs++;
    return AppUpdateHandoff.downloadRevealed;
  }
}

class FakeAdapter implements HttpClientAdapter {
  Future<Map<String, Object?>> Function() respond;
  int requests = 0;
  int publicRequests = 0;
  String? publicLocation;
  ResponseBody? apiFailure;
  final started = Completer<void>();
  FakeAdapter(this.respond);
  @override
  Future<ResponseBody> fetch(RequestOptions options,
      Stream<Uint8List>? requestStream, Future<void>? cancelFuture) async {
    if (options.uri.toString() ==
        'https://github.com/hafijulali/webexlite/releases/latest') {
      publicRequests++;
      expect(options.followRedirects, isFalse);
      expect(
          options.headers.keys.any((k) => k.toLowerCase() == 'authorization'),
          isFalse);
      final location = publicLocation;
      return ResponseBody.fromString('', location == null ? 404 : 302,
          headers: {
            if (location != null) 'location': [location],
          });
    }
    requests++;
    if (!started.isCompleted) started.complete();
    expect(options.followRedirects, isFalse);
    expect(options.headers.keys.any((k) => k.toLowerCase() == 'authorization'),
        isFalse);
    expect(options.uri.toString(),
        'https://api.github.com/repos/hafijulali/webexlite/releases/latest');
    if (apiFailure case final response?) return response;
    return ResponseBody.fromString(jsonEncode(await respond()), 200, headers: {
      Headers.contentTypeHeader: ['application/json']
    });
  }

  @override
  void close({bool force = false}) {}
}

Map<String, Object?> release({String version = '0.3.0', String cpu = 'x64'}) {
  final name = 'webexlite-$version-linux-$cpu.tar.gz';
  return {
    'tag_name': 'v$version',
    'draft': false,
    'prerelease': false,
    'html_url':
        'https://github.com/hafijulali/webexlite/releases/tag/v$version',
    'assets': [
      {
        'id': 42,
        'name': name,
        'state': 'uploaded',
        'size': 100,
        'digest': 'sha256:${List.filled(64, 'a').join()}',
        'browser_download_url':
            'https://github.com/hafijulali/webexlite/releases/download/v$version/$name',
      }
    ],
  };
}

void main() {
  late FakePlatform platform;
  late FakeAdapter adapter;
  late Map<String, Object> settings;
  late AppUpdateController controller;
  AppUpdateController create(
      {Future<void> Function()? beforeHandoff,
      Future<void> Function(String, Object)? save,
      Future<String> Function()? currentVersion,
      Object? Function(String)? read,
      DateTime Function()? now,
      bool automaticAllowed = false}) {
    final dio = Dio()..httpClientAdapter = adapter;
    return AppUpdateController(
        platform: platform,
        currentVersion: currentVersion ?? () async => '0.2.5+2009',
        readSetting: read ?? (key) => settings[key],
        saveSetting: save ??
            (key, value) async {
              settings[key] = value;
            },
        beforeHandoff: beforeHandoff,
        client: dio,
        now: now,
        automaticAllowed: automaticAllowed);
  }

  setUp(() {
    platform = FakePlatform();
    adapter = FakeAdapter(() async => release());
    settings = {};
    controller = create();
  });
  tearDown(() => controller.dispose());

  test('macOS confirms current stable without consuming REST quota', () async {
    platform.platform = 'macos';
    adapter.publicLocation = '/hafijulali/webexlite/releases/tag/v0.2.5';
    await controller.check();
    expect(controller.phase, AppUpdatePhase.current);
    expect(controller.candidate, isNull);
    expect(adapter.publicRequests, 1);
    expect(adapter.requests, 0);
  });

  test('a newer public release uses verified macOS REST assets', () async {
    platform.platform = 'macos';
    adapter.publicLocation =
        'https://github.com/hafijulali/webexlite/releases/tag/v0.3.0';
    const name = 'webexlite-0.3.0-macos-universal.zip';
    final metadata = release();
    final asset = (metadata['assets'] as List).single as Map;
    asset['name'] = name;
    asset['browser_download_url'] =
        'https://github.com/hafijulali/webexlite/releases/download/v0.3.0/$name';
    adapter.respond = () async => metadata;
    await controller.check();
    expect(controller.phase, AppUpdatePhase.available);
    expect(controller.candidate?.name, name);
    expect(adapter.requests, 1);

    asset['digest'] = 'sha256:invalid';
    await controller.check();
    expect(controller.phase, AppUpdatePhase.error);
    expect(controller.candidate, isNull);
    expect(platform.downloads, 0);
  });

  for (final location in [
    'https://example.invalid/hafijulali/webexlite/releases/tag/v0.2.5',
    '/other/webexlite/releases/tag/v0.2.5',
    '/hafijulali/webexlite/releases/tag/v0.2.5-rc.1',
    '/hafijulali/webexlite/releases/tag/v0.2.5?unexpected=1',
  ]) {
    test('macOS ignores an untrusted latest redirect: $location', () async {
      platform.platform = 'macos';
      adapter.publicLocation = location;
      await controller.check();
      expect(adapter.requests, 1);
      expect(controller.phase, AppUpdatePhase.unsupported);
      expect(controller.candidate, isNull);
    });
  }

  test('REST rate limit reports backoff and waits until reset', () async {
    controller.dispose();
    var now = DateTime.utc(2026, 1, 1);
    final reset = now.add(const Duration(minutes: 5));
    platform.platform = 'macos';
    adapter.publicLocation = '/hafijulali/webexlite/releases/tag/v0.3.0';
    adapter.apiFailure = ResponseBody.fromString(
        '{"message":"synthetic private response detail"}', 403,
        headers: {
          Headers.contentTypeHeader: ['application/json'],
          'x-ratelimit-remaining': ['0'],
          'x-ratelimit-reset': ['${reset.millisecondsSinceEpoch ~/ 1000}'],
        });
    controller = create(now: () => now);
    await controller.check();
    expect(controller.phase, AppUpdatePhase.error);
    expect(controller.status, contains('GitHub is limiting'));
    expect(controller.status, isNot(contains('synthetic private')));
    await controller.check();
    expect(adapter.requests, 1);
    expect(controller.candidate, isNull);

    adapter.apiFailure = null;
    now = reset.add(const Duration(seconds: 1));
    await controller.check();
    expect(adapter.requests, 2);
    expect(controller.phase, AppUpdatePhase.unsupported);
  });

  test('manual check selects exact newer stable asset without downloading',
      () async {
    await controller.check();
    expect(controller.phase, AppUpdatePhase.available);
    expect(controller.candidate?.assetId, 42);
    expect(platform.downloads, 0);
    await controller.download();
    expect(controller.phase, AppUpdatePhase.ready);
    expect(controller.progress, 1);
  });
  for (final version in ['0.2.5', '0.2.4', '0.3.0-rc.1', '01.3.0']) {
    test('does not offer $version', () async {
      adapter.respond = () async => release(version: version);
      await controller.check();
      expect(controller.candidate, isNull);
      expect(platform.downloads, 0);
    });
  }
  test('missing digest and wrong architecture never offer unsafe fallback',
      () async {
    final data = release();
    (data['assets'] as List).first.remove('digest');
    adapter.respond = () async => data;
    await controller.check();
    expect(controller.candidate, isNull);
    adapter.respond = () async => release(cpu: 'arm64');
    await controller.check();
    expect(controller.candidate, isNull);
    expect(controller.phase, AppUpdatePhase.unsupported);
  });
  test('cancel fences a late metadata completion', () async {
    final pending = Completer<Map<String, Object?>>();
    adapter.respond = () => pending.future;
    final check = controller.check();
    await adapter.started.future;
    controller.cancel();
    pending.complete(release());
    await check;
    expect(controller.phase, AppUpdatePhase.idle);
    expect(controller.candidate, isNull);
  });
  test('single flight rejects overlapping checks', () async {
    final pending = Completer<Map<String, Object?>>();
    adapter.respond = () => pending.future;
    final first = controller.check();
    await adapter.started.future;
    await controller.check();
    expect(adapter.requests, 1);
    pending.complete(release());
    await first;
  });
  test('initialization returns while automatic request is pending', () async {
    controller.dispose();
    final pending = Completer<Map<String, Object?>>();
    adapter.respond = () => pending.future;
    controller = create(automaticAllowed: true);
    await controller.initialize();
    await adapter.started.future;
    expect(adapter.requests, 1);
    pending.complete(release());
    for (var i = 0; i < 20 && platform.downloads == 0; i++) {
      await Future<void>.delayed(const Duration(milliseconds: 1));
    }
    expect(platform.downloads, 1);
  });
  test('failed preference persistence rolls back and reports sanitized error',
      () async {
    controller.dispose();
    controller =
        create(save: (key, value) async => throw StateError('secret token'));
    await controller.setAutomaticChecks(false);
    expect(controller.automaticChecks, isTrue);
    expect(controller.status, isNot(contains('secret')));
    expect(controller.phase, AppUpdatePhase.error);
  });
  test('handoff waits for draft drain and never claims installation', () async {
    controller.dispose();
    final drain = Completer<void>();
    controller = create(beforeHandoff: () => drain.future);
    await controller.check();
    await controller.download();
    final handoff = controller.handoff();
    await Future<void>.delayed(Duration.zero);
    expect(platform.handoffs, 0);
    drain.complete();
    expect(await handoff, AppUpdateHandoff.downloadRevealed);
    expect(controller.status, isNot(contains('installed')));
  });
  test('timeout and malformed metadata are sanitized', () async {
    adapter.respond = () async => throw TimeoutException('private host');
    await controller.check();
    expect(controller.phase, AppUpdatePhase.error);
    expect(controller.status, isNot(contains('private')));
    adapter.respond = () async => {'tag_name': '../../unsafe'};
    await controller.check();
    expect(controller.candidate, isNull);
  });
  for (final change in <String, Object?>{
    'size': 256 * 1024 * 1024 + 1,
    'id': 0,
    'state': 'new',
    'digest': 'sha256:short',
    'browser_download_url': 'https://evil.invalid/update',
  }.entries) {
    test('rejects unsafe asset ${change.key}', () async {
      final data = release();
      (data['assets'] as List).first[change.key] = change.value;
      adapter.respond = () async => data;
      await controller.check();
      expect(controller.candidate, isNull);
      expect(controller.phase, AppUpdatePhase.error);
    });
  }
  test('partial release never falls back to a different platform', () async {
    platform.platform = 'macos';
    await controller.check();
    expect(controller.phase, AppUpdatePhase.unsupported);
    expect(controller.candidate, isNull);
  });
  test('automatic setting disables and fences pending work', () async {
    final pending = Completer<Map<String, Object?>>();
    adapter.respond = () => pending.future;
    final check = controller.check();
    await adapter.started.future;
    await controller.setAutomaticChecks(false);
    pending.complete(release());
    await check;
    expect(controller.candidate, isNull);
    expect(platform.downloads, 0);
    expect(controller.automaticChecks, isFalse);
  });
  test('debug initialization does not contact GitHub', () async {
    await controller.initialize();
    await Future<void>.delayed(Duration.zero);
    expect(adapter.requests, 0);
    await controller.check();
    expect(adapter.requests, 1);
  });
  test('persisted recent check suppresses startup check', () async {
    controller.dispose();
    settings['app_update_last_check'] =
        DateTime.now().toUtc().toIso8601String();
    controller = create(automaticAllowed: true);
    await controller.initialize();
    await Future<void>.delayed(Duration.zero);
    expect(adapter.requests, 0);
  });
  test(
      'browser-only platform can hand off validated newer release without asset',
      () async {
    platform.platform = 'ios';
    platform.canDownload = false;
    await controller.check();
    expect(controller.phase, AppUpdatePhase.available);
    expect(controller.candidate, isNull);
    expect(await controller.handoff(), AppUpdateHandoff.downloadRevealed);
    expect(platform.downloads, 0);
  });
  test('late download cannot restore ready state after cancellation', () async {
    await controller.check();
    platform.pendingDownload = Completer<DownloadedAppUpdate>();
    final download = controller.download();
    expect(controller.phase, AppUpdatePhase.downloading);
    controller.cancel();
    platform.pendingDownload!
        .complete(const DownloadedAppUpdate('/synthetic/late'));
    await download;
    expect(controller.phase, AppUpdatePhase.idle);
    expect(controller.downloaded, isNull);
  });
  test('disposed controller ignores late metadata', () async {
    final pending = Completer<Map<String, Object?>>();
    adapter.respond = () => pending.future;
    final check = controller.check();
    await adapter.started.future;
    controller.dispose();
    pending.complete(release());
    await check;
    expect(controller.candidate, isNull);
  });
  test('unknown desktop CPU is unsupported rather than browser-only', () async {
    platform.cpu = null;
    platform.canDownload = false;
    await controller.check();
    expect(controller.phase, AppUpdatePhase.unsupported);
    expect(await controller.handoff(), isNull);
  });
  test('failed draft drain prevents handoff', () async {
    controller.dispose();
    controller =
        create(beforeHandoff: () async => throw StateError('private draft'));
    await controller.check();
    await controller.download();
    expect(await controller.handoff(), isNull);
    expect(platform.handoffs, 0);
    expect(controller.status, isNot(contains('private')));
  });
  test('Android armv7 is eligible but desktop armv7 is not', () async {
    platform.platform = 'android';
    platform.cpu = 'armv7';
    final data = release(cpu: 'armv7');
    final asset = (data['assets'] as List).first as Map;
    final name = 'webexlite-0.3.0-android-armv7.apk';
    asset['name'] = name;
    asset['browser_download_url'] =
        'https://github.com/hafijulali/webexlite/releases/download/v0.3.0/$name';
    adapter.respond = () async => data;
    await controller.check();
    expect(controller.phase, AppUpdatePhase.available);
    platform.platform = 'linux';
    await controller.check();
    expect(controller.phase, AppUpdatePhase.unsupported);
  });
  testWidgets('current version lookup is bounded', (tester) async {
    controller.dispose();
    controller = create(currentVersion: () => Completer<String>().future);
    final checking = controller.check();
    await tester.pump(const Duration(seconds: 31));
    await checking;
    expect(controller.phase, AppUpdatePhase.error);
    expect(adapter.requests, 0);
  });
  test('stale preference failure cannot undo later successful choice',
      () async {
    controller.dispose();
    final firstWrite = Completer<void>();
    var calls = 0;
    controller = create(save: (key, value) async {
      if (calls++ == 0) await firstWrite.future;
      settings[key] = value;
    });
    final first = controller.setAutomaticChecks(false);
    final second = controller.setAutomaticChecks(true);
    firstWrite.completeError(StateError('synthetic failure'));
    await first;
    await second;
    expect(controller.automaticChecks, isTrue);
    expect(settings['app_update_automatic_checks'], isTrue);
  });
  test('verified download is restored only after platform revalidation',
      () async {
    await controller.check();
    await controller.download();
    expect(settings['app_update_ready'], isA<Map>());
    controller.dispose();
    controller = create();
    await controller.initialize();
    expect(platform.validations, 1);
    expect(controller.phase, AppUpdatePhase.ready);
    expect(controller.downloaded?.path, '/synthetic/update');
    await controller.check();
    expect(controller.phase, AppUpdatePhase.ready);
    expect(platform.downloads, 1);
  });
  test('missing or tampered cached file is not restored', () async {
    await controller.check();
    await controller.download();
    platform.validDownloaded = false;
    controller.dispose();
    controller = create();
    await controller.initialize();
    expect(controller.phase, isNot(AppUpdatePhase.ready));
    expect(controller.downloaded, isNull);
    expect(settings['app_update_ready'], isEmpty);
  });
  test('corrupt cached metadata is rejected before reading any file', () async {
    await controller.check();
    await controller.download();
    final cache = settings['app_update_ready'] as Map;
    cache['uri'] = 'https://evil.invalid/untrusted';
    controller.dispose();
    controller = create();
    await controller.initialize();
    expect(platform.validations, 0);
    expect(controller.downloaded, isNull);
  });
  test('download persistence failure remains ready with explicit warning',
      () async {
    controller.dispose();
    controller = create(save: (key, value) async {
      if (key == 'app_update_ready') {
        throw StateError('synthetic write failure');
      }
      settings[key] = value;
    });
    await controller.check();
    await controller.download();
    expect(controller.phase, AppUpdatePhase.ready);
    expect(controller.status, contains('not saved'));
  });
  testWidgets('cancel retains a bounded daily automatic check', (tester) async {
    controller.dispose();
    controller = create(automaticAllowed: true);
    await controller.initialize();
    controller.cancel();
    await tester.pump(const Duration(hours: 23));
    expect(adapter.requests, 0);
    await tester.pump(const Duration(hours: 1, seconds: 1));
    for (var i = 0; i < 8; i++) {
      await tester.pump();
    }
    expect(adapter.requests, 1);
    controller.dispose();
  });
  test('failed explicit check preserves an already verified ready update',
      () async {
    await controller.check();
    await controller.download();
    controller.dispose();
    controller = create();
    await controller.initialize();
    adapter.respond = () async => throw TimeoutException('synthetic offline');
    await controller.check();
    expect(controller.phase, AppUpdatePhase.ready);
    expect(controller.downloaded?.path, '/synthetic/update');
    expect(controller.status, contains('could not check'));
    expect(await controller.handoff(), AppUpdateHandoff.downloadRevealed);
  });
  test(
      'disabling automatic preferences preserves an idle restored ready update',
      () async {
    await controller.check();
    await controller.download();
    controller.dispose();
    controller = create();
    await controller.initialize();
    final asset = controller.candidate;
    await controller.setAutomaticDownloads(false);
    expect(controller.phase, AppUpdatePhase.ready);
    expect(controller.downloaded?.path, '/synthetic/update');
    expect(controller.candidate, same(asset));
    await controller.setAutomaticChecks(false);
    expect(controller.phase, AppUpdatePhase.ready);
    expect(controller.downloaded?.path, '/synthetic/update');
    expect(controller.candidate, same(asset));
    expect(await controller.handoff(), AppUpdateHandoff.downloadRevealed);
  });
  test('reschedule preference failure cannot trigger automatic download',
      () async {
    controller.dispose();
    var failReads = false;
    final completed = Completer<void>();
    controller = create(
        automaticAllowed: true,
        read: (key) {
          if (failReads) throw StateError('synthetic read failure');
          return settings[key];
        },
        save: (key, value) async {
          settings[key] = value;
          if (key == 'app_update_last_check') {
            failReads = true;
            completed.complete();
          }
        });
    await controller.initialize();
    await completed.future;
    await Future<void>.delayed(Duration.zero);
    expect(controller.phase, AppUpdatePhase.error);
    expect(platform.downloads, 0);
  });
  test('preference change preserves ready file while its cache save is pending',
      () async {
    controller.dispose();
    final saving = Completer<void>();
    final finishSave = Completer<void>();
    controller = create(save: (key, value) async {
      if (key == 'app_update_ready' && value is Map && value.isNotEmpty) {
        saving.complete();
        await finishSave.future;
      }
      settings[key] = value;
    });
    await controller.check();
    final download = controller.download();
    await saving.future;
    await controller.setAutomaticDownloads(false);
    expect(controller.phase, AppUpdatePhase.ready);
    expect(controller.downloaded?.path, '/synthetic/update');
    finishSave.complete();
    await download;
    expect(controller.phase, AppUpdatePhase.ready);
  });
  for (final change in <String, Object?>{
    'size': 0,
    'assetId': 0,
    'sha256': 'fake',
    'version': '0.2.4',
    'name': 'webexlite-0.3.0-linux-arm64.tar.gz',
    'path': '',
    'releaseUri': 'https://evil.invalid/release',
  }.entries) {
    test('rejects cached metadata ${change.key} before file validation',
        () async {
      await controller.check();
      await controller.download();
      (settings['app_update_ready'] as Map)[change.key] = change.value;
      controller.dispose();
      controller = create();
      await controller.initialize();
      expect(platform.validations, 0);
      expect(controller.downloaded, isNull);
    });
  }
}
