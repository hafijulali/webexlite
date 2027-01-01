import 'webex_rest_diagnostics.dart';
import 'dart:ffi' show Abi;
import 'dart:io';

import 'package:cryptography/dart.dart' show DartSha256;
import 'package:dio/dio.dart';
import 'package:flutter/services.dart';
import 'package:path/path.dart' as p;
import 'package:path_provider/path_provider.dart';
import 'package:url_launcher/url_launcher.dart';
import 'package:uuid/uuid.dart';
import 'app_update_contract.dart';
import 'android_storage_budget.dart';

AppUpdatePlatform createAppUpdatePlatform() => NativeAppUpdatePlatform();

class NativeAppUpdatePlatform implements AppUpdatePlatform {
  NativeAppUpdatePlatform(
      {String? platformName,
      String? cpuName,
      Dio? dio,
      Future<Directory> Function()? temporaryDirectory,
      Future<void> Function(String platform, String path)? revealFile,
      MethodChannel? channel})
      : platform = platformName ?? Platform.operatingSystem,
        cpu = cpuName ?? _currentCpu(),
        _dio = dio ??
            attachWebexRestDiagnostics(
                Dio(BaseOptions(connectTimeout: const Duration(seconds: 30))),
                operation: 'updateDownload'),
        _temporaryDirectory = temporaryDirectory ?? getTemporaryDirectory,
        _revealFile = revealFile ?? _reveal,
        _channel = channel ?? const MethodChannel('webexlite/updates');

  static const maxBytes = 256 * 1024 * 1024;
  static const _cdnHosts = {
    'release-assets.githubusercontent.com',
    'objects.githubusercontent.com',
    'github-releases.githubusercontent.com'
  };
  final Dio _dio;
  final Future<Directory> Function() _temporaryDirectory;
  final Future<void> Function(String, String) _revealFile;
  final MethodChannel _channel;
  CancelToken? _cancel;
  @override
  final String platform;
  @override
  final String? cpu;
  static String? _currentCpu() {
    final abi = Abi.current().toString().split('_').last;
    return switch (abi) {
      'arm64' => 'arm64',
      'arm' => 'armv7',
      'x64' => 'x64',
      _ => null
    };
  }

  @override
  bool get canDownload =>
      {'android', 'macos', 'windows', 'linux'}.contains(platform) &&
      cpu != null;
  @override
  bool get canInstall => platform == 'android';
  @override
  String get actionLabel => switch (platform) {
        'android' => 'Install update',
        'ios' => 'View release',
        _ => 'Show downloaded update',
      };
  @override
  String get guidance => switch (platform) {
        'android' =>
          'Android will verify the app and ask you to confirm installation. You may need to allow updates from this app.',
        'ios' =>
          'Use the approved App Store, TestFlight, or organization-managed distribution. GitHub downloads cannot install an iOS update.',
        _ =>
          'The verified download will be revealed. Close WebexLite and replace it manually using your operating system; your app data is retained.',
      };

  static bool _trusted(Uri uri, {required bool initial}) {
    if (uri.scheme != 'https' ||
        uri.userInfo.isNotEmpty ||
        uri.port != 443 ||
        uri.fragment.isNotEmpty) {
      return false;
    }
    if (uri.host == 'github.com') {
      final s = uri.pathSegments;
      return s.length == 6 &&
          s[0] == 'hafijulali' &&
          s[1] == 'webexlite' &&
          s[2] == 'releases' &&
          s[3] == 'download' &&
          s[4].isNotEmpty &&
          s[5].isNotEmpty;
    }
    return !initial && _cdnHosts.contains(uri.host);
  }

  @override
  Future<DownloadedAppUpdate> download(AppReleaseAsset asset,
      {required void Function(int, int) onProgress}) async {
    if (!canDownload ||
        _cancel != null ||
        !_trusted(asset.uri, initial: true) ||
        asset.size <= 0 ||
        asset.size > maxBytes ||
        !RegExp(r'^[a-fA-F0-9]{64}$').hasMatch(asset.sha256)) {
      throw StateError(
          'Update download is unavailable or its metadata is invalid.');
    }
    final token = CancelToken();
    _cancel = token;
    return reserveAndroidStorage(
      asset.size,
      () => _downloadVerified(asset, token, onProgress),
    ).whenComplete(() => _cancel = null);
  }

  Future<DownloadedAppUpdate> _downloadVerified(AppReleaseAsset asset,
      CancelToken token, void Function(int, int) onProgress) async {
    File? partial;
    var ownsPartial = false;
    RandomAccessFile? output;
    final elapsed = Stopwatch()..start();
    try {
      final root = await _temporaryDirectory();
      final directory =
          await Directory(p.join(await root.resolveSymbolicLinks(), 'updates'))
              .create(recursive: true);
      if (await FileSystemEntity.type(directory.path, followLinks: false) !=
              FileSystemEntityType.directory ||
          await directory.resolveSymbolicLinks() !=
              p.normalize(p.absolute(directory.path))) {
        throw StateError('Invalid update directory.');
      }
      final extension = asset.name.toLowerCase().endsWith('.tar.gz')
          ? '.tar.gz'
          : switch (p.extension(asset.name).toLowerCase()) {
              '.apk' => '.apk',
              '.zip' => '.zip',
              '.dmg' => '.dmg',
              '.exe' => '.exe',
              _ => '.bin',
            };
      final target = p.join(directory.path, '${const Uuid().v4()}$extension');
      partial = File('$target.part');
      await partial.create(exclusive: true);
      ownsPartial = true;
      output = await partial.open(mode: FileMode.writeOnly);
      Uri uri = asset.uri;
      Response<ResponseBody>? response;
      for (var redirects = 0; redirects <= 5; redirects++) {
        if (token.isCancelled) throw StateError('Cancelled.');
        if (elapsed.elapsed > const Duration(minutes: 10)) {
          throw StateError('Update timed out.');
        }
        if (!_trusted(uri, initial: redirects == 0)) {
          throw StateError('Unsafe update redirect.');
        }
        response = await _dio.getUri<ResponseBody>(uri,
            cancelToken: token,
            options: Options(
                responseType: ResponseType.stream,
                followRedirects: false,
                sendTimeout: const Duration(seconds: 30),
                receiveTimeout: const Duration(seconds: 30),
                validateStatus: (_) => true,
                headers: {'Accept': 'application/octet-stream'}));
        if ({301, 302, 303, 307, 308}.contains(response.statusCode)) {
          await response.data?.stream.listen((_) {}).cancel();
          final location = response.headers.value('location');
          if (location == null || redirects == 5) {
            throw StateError('Invalid update redirect.');
          }
          uri = uri.resolve(location);
          continue;
        }
        break;
      }
      if (response?.statusCode != 200 || response?.data == null) {
        await response?.data?.stream.listen((_) {}).cancel();
        throw StateError('Update download failed.');
      }
      final lengthHeader = response!.headers.value('content-length');
      if (lengthHeader != null && int.tryParse(lengthHeader) != asset.size) {
        await response.data!.stream.listen((_) {}).cancel();
        throw StateError('Unexpected update size.');
      }
      var received = 0;
      await for (final bytes
          in response.data!.stream.timeout(const Duration(seconds: 30))) {
        if (token.isCancelled) throw StateError('Cancelled.');
        if (elapsed.elapsed > const Duration(minutes: 10)) {
          throw StateError('Update timed out.');
        }
        received += bytes.length;
        if (received > asset.size || received > maxBytes) {
          throw StateError('Update exceeds expected size.');
        }
        await output.writeFrom(bytes);
        onProgress(received, asset.size);
      }
      if (token.isCancelled) throw StateError('Cancelled.');
      await output.close();
      output = null;
      await _verify(asset, partial);
      if (token.isCancelled) throw StateError('Cancelled.');
      if (await FileSystemEntity.type(target, followLinks: false) !=
          FileSystemEntityType.notFound) {
        throw StateError('Update path already exists.');
      }
      final downloaded = await partial.rename(target);
      partial = null;
      return DownloadedAppUpdate(downloaded.path);
    } catch (_) {
      throw StateError(token.isCancelled
          ? 'Update download cancelled.'
          : 'Update download failed verification or could not be completed.');
    } finally {
      try {
        await output?.close();
        if (ownsPartial && partial != null && await partial.exists()) {
          await partial.delete();
        }
      } catch (_) {
        throw StateError('The temporary update file could not be cleaned up.');
      }
    }
  }

  Future<void> _verify(AppReleaseAsset asset, File file) async {
    if (await FileSystemEntity.type(file.path, followLinks: false) !=
            FileSystemEntityType.file ||
        await file.length() != asset.size ||
        asset.size <= 0 ||
        asset.size > maxBytes) {
      throw StateError('Invalid update file.');
    }
    // Explicit incremental implementation: the generic HashSink may buffer its input.
    final sink = const DartSha256().newHashSink();
    var hashed = 0;
    await for (final chunk in file.openRead()) {
      hashed += chunk.length;
      if (hashed > asset.size || hashed > maxBytes) {
        throw StateError('Invalid update size.');
      }
      sink.add(chunk);
    }
    if (hashed != asset.size) throw StateError('Invalid update size.');
    sink.close();
    final digest = await sink.hash();
    final hex =
        digest.bytes.map((b) => b.toRadixString(16).padLeft(2, '0')).join();
    if (hex != asset.sha256.toLowerCase()) {
      throw StateError('Update integrity verification failed.');
    }
  }

  @override
  Future<void> cancelDownload() async => _cancel?.cancel();

  @override
  Future<bool> validateDownloaded(
      AppReleaseAsset asset, DownloadedAppUpdate downloaded) async {
    try {
      final file = File(downloaded.path);
      final temporary = await _temporaryDirectory();
      final directory =
          Directory(p.join(await temporary.resolveSymbolicLinks(), 'updates'));
      if (await FileSystemEntity.type(directory.path, followLinks: false) !=
          FileSystemEntityType.directory) {
        return false;
      }
      final root = await directory.resolveSymbolicLinks();
      if (root != p.normalize(p.absolute(directory.path)) ||
          !p.isWithin(root, await file.resolveSymbolicLinks()) ||
          p.dirname(p.absolute(file.path)) != root) {
        return false;
      }
      await _verify(asset, file);
      return true;
    } catch (_) {
      return false;
    }
  }

  @override
  Future<AppUpdateHandoff> handoff(
      AppReleaseAsset? asset, DownloadedAppUpdate? downloaded) async {
    if (platform == 'ios') {
      final releaseUri = asset?.releaseUri ??
          Uri.parse('https://github.com/hafijulali/webexlite/releases/latest');
      if (releaseUri.scheme != 'https' ||
          releaseUri.host != 'github.com' ||
          !releaseUri.path.startsWith('/hafijulali/webexlite/releases/') ||
          releaseUri.userInfo.isNotEmpty ||
          releaseUri.port != 443) {
        throw StateError('Invalid release link.');
      }
      try {
        return await launchUrl(releaseUri, mode: LaunchMode.externalApplication)
                .timeout(const Duration(seconds: 15))
            ? AppUpdateHandoff.browserOpened
            : AppUpdateHandoff.unsupported;
      } catch (_) {
        throw StateError('The release link could not be opened.');
      }
    }
    if (!canDownload || asset == null || downloaded == null) {
      return AppUpdateHandoff.unsupported;
    }
    try {
      final file = File(downloaded.path);
      if (!await validateDownloaded(asset, downloaded)) {
        throw StateError('Invalid update file.');
      }
      if (platform == 'android') {
        final result = await _channel.invokeMethod<String>(
            'installVerifiedApk', {
          'path': file.path,
          'expectedVersion': asset.version
        }).timeout(const Duration(seconds: 15));
        return switch (result) {
          'installerOpened' => AppUpdateHandoff.installerOpened,
          'permissionRequired' => AppUpdateHandoff.permissionRequired,
          _ => AppUpdateHandoff.unsupported
        };
      }
      await _revealFile(platform, file.path);
      return AppUpdateHandoff.downloadRevealed;
    } catch (_) {
      throw StateError(
          'The verified update could not be handed to the operating system.');
    }
  }

  static Future<void> _reveal(String platform, String path) async {
    final (program, arguments) = switch (platform) {
      'macos' => ('/usr/bin/open', ['-R', path]),
      'windows' => ('explorer.exe', ['/select,', path]),
      'linux' => ('xdg-open', [p.dirname(path)]),
      _ => throw UnsupportedError('File reveal unavailable.'),
    };
    final result = await Process.run(program, arguments)
        .timeout(const Duration(seconds: 15));
    if (result.exitCode != 0) {
      throw StateError('Could not reveal the download.');
    }
  }
}
