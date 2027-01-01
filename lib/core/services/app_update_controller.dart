import 'webex_rest_diagnostics.dart';
import 'dart:async';

import 'package:dio/dio.dart';
import 'package:flutter/foundation.dart';

import 'app_update_contract.dart';

enum AppUpdatePhase {
  idle,
  checking,
  current,
  available,
  downloading,
  ready,
  unsupported,
  error
}

/// A device-scoped updater. No Webex client or account credentials are used.
class AppUpdateController extends ChangeNotifier {
  AppUpdateController({
    required this.platform,
    required Future<String> Function() currentVersion,
    required Object? Function(String) readSetting,
    required Future<void> Function(String, Object) saveSetting,
    Future<void> Function()? beforeHandoff,
    Dio? client,
    DateTime Function()? now,
    this.automaticAllowed = true,
  })  : _currentVersion = currentVersion,
        _readSetting = readSetting,
        _saveSetting = saveSetting,
        _beforeHandoff = beforeHandoff,
        _client = client ??
            attachWebexRestDiagnostics(
                Dio(BaseOptions(connectTimeout: const Duration(seconds: 15))),
                operation: 'updateCheck'),
        _now = now ?? DateTime.now;

  final AppUpdatePlatform platform;
  final bool automaticAllowed;
  final Future<String> Function() _currentVersion;
  final Object? Function(String) _readSetting;
  final Future<void> Function(String, Object) _saveSetting;
  final Future<void> Function()? _beforeHandoff;
  final Dio _client;
  final DateTime Function() _now;
  static const _checksKey = 'app_update_automatic_checks';
  static const _downloadsKey = 'app_update_automatic_downloads';
  static const _lastCheckKey = 'app_update_last_check';
  static const _readyKey = 'app_update_ready';
  static const _repo = 'https://github.com/hafijulali/webexlite';
  static const _api =
      'https://api.github.com/repos/hafijulali/webexlite/releases/latest';
  AppUpdatePhase _phase = AppUpdatePhase.idle;
  AppUpdatePhase get phase => _phase;
  AppReleaseAsset? _candidate;
  AppReleaseAsset? get candidate => _candidate;
  DownloadedAppUpdate? _downloaded;
  DownloadedAppUpdate? get downloaded => _downloaded;
  double? _progress;
  double? get progress => _progress;
  String? _status;
  String? get status => _status;
  bool _automaticChecks = true;
  bool get automaticChecks => _automaticChecks;
  bool _automaticDownloads = true;
  bool get automaticDownloads => _automaticDownloads;
  bool get _browserOnly =>
      platform.platform == 'ios' || platform.platform == 'web';
  bool _disposed = false;
  bool _initialized = false;
  bool _releaseAvailable = false;
  bool _busy = false;
  int _generation = 0;
  Timer? _timer;
  DateTime? _lastAttempt;
  DateTime? _releaseApiRetryAt;
  CancelToken? _cancelToken;
  Future<void> _preferenceWrites = Future<void>.value();
  final Map<String, int> _preferenceRevisions = {};
  final Map<String, bool> _persistedPreferences = {};

  void _emit() {
    if (!_disposed) notifyListeners();
  }

  bool _active(int generation) => !_disposed && generation == _generation;

  Future<void> initialize() async {
    if (_initialized || _disposed) return;
    _initialized = true;
    try {
      _automaticChecks = _readSetting(_checksKey) != false;
      _automaticDownloads = _readSetting(_downloadsKey) != false;
      _persistedPreferences[_checksKey] = _automaticChecks;
      _persistedPreferences[_downloadsKey] = _automaticDownloads;
      final generation = _generation;
      await _restoreReady(generation);
      if (!_active(generation)) return;
      _emit();
      _schedule();
    } catch (_) {
      _fail('Update preferences could not be loaded.');
    }
  }

  void _schedule() {
    _timer?.cancel();
    if (_disposed || !automaticAllowed || !_automaticChecks) return;
    final saved = _readSetting(_lastCheckKey);
    var last = saved is String ? DateTime.tryParse(saved) : null;
    if (_lastAttempt != null && (last == null || _lastAttempt!.isAfter(last))) {
      last = _lastAttempt;
    }
    final remaining = last == null
        ? Duration.zero
        : const Duration(hours: 24) - _now().difference(last);
    // A future clock value cannot delay checks indefinitely.
    final delay = remaining.isNegative
        ? Duration.zero
        : remaining > const Duration(hours: 24)
            ? const Duration(hours: 24)
            : remaining;
    _timer = Timer(delay, () {
      unawaited(check(manual: false));
    });
  }

  Future<void> check({bool manual = true}) async {
    if (_disposed ||
        _busy ||
        (!manual && (!automaticAllowed || !_automaticChecks))) {
      return;
    }
    _busy = true;
    _lastAttempt = _now();
    final generation = ++_generation;
    _phase = AppUpdatePhase.checking;
    _status = 'Checking for updates…';
    final previousAsset = _candidate;
    final previousDownload = _downloaded;
    _candidate = null;
    _releaseAvailable = false;
    _downloaded = null;
    _progress = null;
    _emit();
    var autoDownload = false;
    final elapsed = Stopwatch()..start();
    var checkStep = 'installedVersion';
    _Version? installed;
    try {
      installed = _Version.parse(
          await _currentVersion().timeout(const Duration(seconds: 10)));
      if (installed == null) throw const FormatException();
      if (!_active(generation)) return;
      _cancelToken = CancelToken();
      checkStep = 'releaseLookup';
      final publicLatest = platform.platform == 'macos'
          ? await _publicLatestVersion(_cancelToken!)
          : null;
      if (!_active(generation)) return;
      Map? data;
      var latest = publicLatest;
      if (latest == null || latest.newerThan(installed)) {
        if (_releaseApiRetryAt?.isAfter(_now()) ?? false) {
          throw const _ReleaseApiRateLimited();
        }
        final response = await _client
            .get<Object?>(
              _api,
              cancelToken: _cancelToken,
              options: Options(
                followRedirects: false,
                sendTimeout: const Duration(seconds: 15),
                receiveTimeout: const Duration(seconds: 20),
                headers: {
                  'Accept': 'application/vnd.github+json',
                  'User-Agent': 'WebexLite-Updater'
                },
              ),
            )
            .timeout(const Duration(seconds: 30));
        if (!_active(generation)) return;
        checkStep = 'releaseMetadata';
        if (response.statusCode != 200 || response.data is! Map) {
          throw const FormatException();
        }
        data = response.data as Map;
        final tag = data['tag_name'];
        latest = tag is String ? _Version.parse(tag) : null;
        if (latest == null ||
            data['draft'] == true ||
            data['prerelease'] == true) {
          throw const FormatException();
        }
      }
      if (!latest.newerThan(installed)) {
        checkStep = 'settings';
        await _clearReady();
        if (!_active(generation)) return;
        _phase = AppUpdatePhase.current;
        _status = 'You are using the latest stable version.';
      } else {
        final release = data!;
        final tag = release['tag_name'];
        final releaseUri = Uri.parse('$_repo/releases/tag/$tag');
        if (release['html_url'] != releaseUri.toString() ||
            release['assets'] is! List) {
          throw const FormatException();
        }
        final names = _assetNames(latest.text);
        final assets = release['assets'] as List;
        for (final name in names) {
          final matches =
              assets.whereType<Map>().where((a) => a['name'] == name).toList();
          if (matches.isEmpty) continue;
          if (matches.length != 1) throw const FormatException();
          final asset = matches.single;
          final id = asset['id'];
          final size = asset['size'];
          final digest = asset['digest'];
          final uri = Uri.parse('$_repo/releases/download/$tag/$name');
          if ((asset['state'] != null && asset['state'] != 'uploaded') ||
              id is! int ||
              id <= 0 ||
              size is! int ||
              size < 1 ||
              size > 256 * 1024 * 1024 ||
              digest is! String ||
              digest.length != 71 ||
              !RegExp(r'^sha256:[a-fA-F0-9]{64}$').hasMatch(digest) ||
              asset['browser_download_url'] != uri.toString()) {
            throw const FormatException();
          }
          _candidate = AppReleaseAsset(
              version: latest.text,
              name: name,
              uri: uri,
              releaseUri: releaseUri,
              size: size,
              sha256: digest.substring(7).toLowerCase(),
              assetId: id);
          break;
        }
        _releaseAvailable = true;
        if (_candidate == null && !_browserOnly) {
          _phase = AppUpdatePhase.unsupported;
          _status =
              'A newer stable release exists, but no verified package is available for this device. ${platform.guidance}';
        } else {
          _phase = AppUpdatePhase.available;
          _status = 'Version ${latest.text} is available. ${platform.guidance}';
          autoDownload = !manual && _automaticDownloads && platform.canDownload;
        }
        final selected = _candidate;
        if (previousAsset != null &&
            previousDownload != null &&
            (selected == null || _sameAsset(previousAsset, selected)) &&
            _Version.parse(previousAsset.version)!.newerThan(installed) &&
            await platform
                .validateDownloaded(previousAsset, previousDownload)
                .timeout(const Duration(seconds: 30))) {
          if (!_active(generation)) return;
          _candidate = previousAsset;
          _downloaded = previousDownload;
          _phase = AppUpdatePhase.ready;
          _progress = 1;
          _status = 'Verified update is ready. ${platform.guidance}';
          autoDownload = false;
        }
      }
      checkStep = 'settings';
      await _saveSetting(_lastCheckKey, _now().toUtc().toIso8601String());
    } catch (error) {
      if (_active(generation)) {
        autoDownload = false;
        _cancelToken?.cancel();
        final response = error is DioException ? error.response : null;
        final rateLimited = error is _ReleaseApiRateLimited ||
            (response != null && _recordReleaseRateLimit(response));
        final errorType = error is DioException
            ? error.type.name
            : error.runtimeType.toString();
        debugPrint('App update check failed: phase=$checkStep '
            'durationMs=${elapsed.elapsedMilliseconds} '
            'error=$errorType httpStatus=${response?.statusCode ?? "none"}');
        _fail(rateLimited
            ? 'GitHub is limiting update checks. Try again later.'
            : 'Could not check for updates. Try again later.');
        if (previousAsset != null &&
            previousDownload != null &&
            (installed == null ||
                _Version.parse(previousAsset.version)!.newerThan(installed))) {
          try {
            final valid = await platform
                .validateDownloaded(previousAsset, previousDownload)
                .timeout(const Duration(seconds: 30));
            if (_active(generation) && valid) {
              _candidate = previousAsset;
              _downloaded = previousDownload;
              _phase = AppUpdatePhase.ready;
              _progress = 1;
              _releaseAvailable = true;
              _status =
                  'Verified update is ready; could not check for newer releases. ${platform.guidance}';
            }
          } catch (_) {/* Keep the sanitized check failure. */}
        }
      }
    } finally {
      if (_active(generation)) {
        _busy = false;
        _cancelToken = null;
        _emit();
        try {
          _schedule();
        } catch (_) {
          autoDownload = false;
          _fail('Update preferences could not be loaded.');
        }
      }
    }
    if (_active(generation) &&
        autoDownload &&
        _automaticChecks &&
        _automaticDownloads) {
      await download();
    }
  }

  // GitHub's public latest link can confirm that no update is needed.
  // Newer versions still require the REST release and verified asset metadata.
  Future<_Version?> _publicLatestVersion(CancelToken token) async {
    final latest = Uri.parse('$_repo/releases/latest');
    try {
      final response = await _client
          .getUri<String>(
            latest,
            cancelToken: token,
            options: Options(
              followRedirects: false,
              responseType: ResponseType.plain,
              receiveTimeout: const Duration(seconds: 10),
              validateStatus: (status) => status == 302,
              headers: {'User-Agent': 'WebexLite-Updater'},
            ),
          )
          .timeout(const Duration(seconds: 10));
      if (response.statusCode != 302) return null;
      final location = response.headers['location'];
      if (location == null || location.length != 1) return null;
      final target = latest.resolve(location.single);
      final tag = target.pathSegments.lastOrNull;
      final version = tag == null ? null : _Version.parse(tag);
      if (version == null ||
          target.toString() != '$_repo/releases/tag/v${version.text}') {
        return null;
      }
      return version;
    } on DioException {
      return null;
    } on FormatException {
      return null;
    } on TimeoutException {
      return null;
    }
  }

  bool _recordReleaseRateLimit(Response<dynamic> response) {
    final headers = response.headers;
    final exhausted = headers['x-ratelimit-remaining']?.firstOrNull == '0';
    final retryAfter = int.tryParse(headers['retry-after']?.firstOrNull ?? '');
    if (response.statusCode != 429 &&
        (response.statusCode != 403 || (!exhausted && retryAfter == null))) {
      return false;
    }
    final now = _now();
    final reset = int.tryParse(headers['x-ratelimit-reset']?.firstOrNull ?? '');
    var retryAt = now.add(const Duration(minutes: 1));
    if (exhausted && reset != null && reset > 0 && reset <= 8640000000000) {
      final resetAt = DateTime.fromMillisecondsSinceEpoch(reset * 1000);
      if (resetAt.isAfter(now)) retryAt = resetAt;
    }
    if (retryAfter != null && retryAfter > 0 && retryAfter <= 2147483647) {
      final retryAfterTime = now.add(Duration(seconds: retryAfter));
      if (retryAfterTime.isAfter(retryAt)) retryAt = retryAfterTime;
    }
    _releaseApiRetryAt = retryAt;
    return true;
  }

  List<String> _assetNames(String version) {
    final cpu = platform.cpu;
    final os = platform.platform;
    if (!{'x64', 'arm64'}.contains(cpu) &&
        !(os == 'android' && cpu == 'armv7')) {
      return const [];
    }
    final extension = switch (os) {
      'android' => 'apk',
      'macos' || 'windows' => 'zip',
      'linux' => 'tar.gz',
      _ => null
    };
    if (extension == null) return const [];
    return [
      'webexlite-$version-$os-$cpu.$extension',
      if (os == 'macos') 'webexlite-$version-$os-universal.$extension'
    ];
  }

  Future<void> download() async {
    final asset = _candidate;
    if (_disposed || _busy || asset == null) return;
    if (!platform.canDownload) {
      _phase = AppUpdatePhase.unsupported;
      _status = platform.guidance;
      _emit();
      return;
    }
    _busy = true;
    final generation = ++_generation;
    _phase = AppUpdatePhase.downloading;
    _status = 'Downloading verified update…';
    _progress = null;
    _emit();
    try {
      final result =
          await platform.download(asset, onProgress: (received, total) {
        if (!_active(generation)) return;
        _progress = total > 0 ? (received / total).clamp(0.0, 1.0) : null;
        _emit();
      });
      if (!_active(generation)) return;
      _downloaded = result;
      _progress = 1;
      _phase = AppUpdatePhase.ready;
      _status = 'Update downloaded. ${platform.guidance}';
      try {
        await _saveSetting(_readyKey, _readyRecord(asset, result));
      } catch (_) {
        if (_active(generation)) {
          _status =
              'Update downloaded, but not saved for the next app start. ${platform.guidance}';
        }
      }
    } catch (_) {
      if (_active(generation)) {
        _fail('Update download failed. Try again later.');
      }
    } finally {
      if (_active(generation)) {
        _busy = false;
        _emit();
      }
    }
  }

  Future<AppUpdateHandoff?> handoff() async {
    final asset = _candidate;
    if (_disposed ||
        _busy ||
        (asset == null && (!_browserOnly || !_releaseAvailable))) {
      return null;
    }
    _busy = true;
    final generation = ++_generation;
    try {
      await _beforeHandoff?.call();
      if (!_active(generation)) return null;
      final result = await platform.handoff(asset, _downloaded);
      if (!_active(generation)) return null;
      _status = switch (result) {
        AppUpdateHandoff.installerOpened =>
          'Installer opened. Complete installation in the system prompt.',
        AppUpdateHandoff.permissionRequired =>
          'Allow installation in system settings, then try again.',
        AppUpdateHandoff.downloadRevealed =>
          'Download revealed. Install it manually.',
        AppUpdateHandoff.browserOpened => 'Release opened in your browser.',
        AppUpdateHandoff.reloaded => 'Reload requested.',
        AppUpdateHandoff.unsupported => platform.guidance,
      };
      _emit();
      return result;
    } catch (_) {
      if (_active(generation)) {
        _fail('Could not open the update. Your current app remains available.');
      }
      return null;
    } finally {
      if (_active(generation)) _busy = false;
    }
  }

  Future<void> setAutomaticChecks(bool value) =>
      _setPreference(_checksKey, value, true);
  Future<void> setAutomaticDownloads(bool value) =>
      _setPreference(_downloadsKey, value, false);
  Future<void> _setPreference(String key, bool value, bool checks) async {
    if (_disposed) return;
    final previous = checks ? _automaticChecks : _automaticDownloads;
    _persistedPreferences.putIfAbsent(key, () => previous);
    final revision = (_preferenceRevisions[key] ?? 0) + 1;
    _preferenceRevisions[key] = revision;
    if (checks) {
      _automaticChecks = value;
    } else {
      _automaticDownloads = value;
    }
    if (!value &&
        (_phase == AppUpdatePhase.checking ||
            _phase == AppUpdatePhase.downloading)) {
      cancel();
    }
    _emit();
    final write = _preferenceWrites.then((_) async {
      if (_disposed) return;
      try {
        await _saveSetting(key, value);
        _persistedPreferences[key] = value;
      } catch (_) {
        if (_disposed || _preferenceRevisions[key] != revision) return;
        if (checks) {
          _automaticChecks = _persistedPreferences[key]!;
        } else {
          _automaticDownloads = _persistedPreferences[key]!;
        }
        _fail(
            'Update preference could not be saved. Previous setting restored.');
      }
    });
    _preferenceWrites = write;
    await write;
    try {
      _schedule();
    } catch (_) {
      _fail('Update preferences could not be loaded.');
    }
    _emit();
  }

  void cancel() {
    if (_disposed) return;
    ++_generation;
    _busy = false;
    _timer?.cancel();
    _cancelToken?.cancel();
    _cancelToken = null;
    unawaited(platform.cancelDownload().catchError((Object _) {}));
    _phase = AppUpdatePhase.idle;
    _status = 'Update operation cancelled.';
    _candidate = null;
    _releaseAvailable = false;
    _downloaded = null;
    _progress = null;
    _lastAttempt = _now();
    try {
      _schedule();
    } catch (_) {
      _fail('Update preferences could not be loaded.');
    }
    _emit();
  }

  Map<String, Object> _readyRecord(
          AppReleaseAsset asset, DownloadedAppUpdate file) =>
      {
        'version': asset.version,
        'name': asset.name,
        'uri': asset.uri.toString(),
        'releaseUri': asset.releaseUri.toString(),
        'size': asset.size,
        'sha256': asset.sha256,
        'assetId': asset.assetId,
        'path': file.path,
      };

  bool _sameAsset(AppReleaseAsset a, AppReleaseAsset b) =>
      a.version == b.version &&
      a.name == b.name &&
      a.uri == b.uri &&
      a.releaseUri == b.releaseUri &&
      a.size == b.size &&
      a.sha256 == b.sha256 &&
      a.assetId == b.assetId;

  Future<void> _clearReady() => _saveSetting(_readyKey, <String, Object>{});

  Future<void> _restoreReady(int generation) async {
    final saved = _readSetting(_readyKey);
    if (saved == null || (saved is Map && saved.isEmpty)) return;
    try {
      if (saved is! Map || !platform.canDownload) throw const FormatException();
      final version = saved['version'];
      final release = saved['releaseUri'];
      final name = saved['name'];
      final size = saved['size'];
      final id = saved['assetId'];
      final digest = saved['sha256'];
      final path = saved['path'];
      if (version is! String ||
          release is! String ||
          name is! String ||
          size is! int ||
          size < 1 ||
          size > 256 * 1024 * 1024 ||
          id is! int ||
          id <= 0 ||
          digest is! String ||
          digest.length != 64 ||
          !RegExp(r'^[a-fA-F0-9]{64}$').hasMatch(digest) ||
          path is! String ||
          path.isEmpty ||
          path.length > 4096 ||
          path.codeUnits.contains(0) ||
          !release.startsWith('$_repo/releases/tag/')) {
        throw const FormatException();
      }
      final tag = release.substring('$_repo/releases/tag/'.length);
      final parsed = _Version.parse(tag);
      final installed = _Version.parse(
          await _currentVersion().timeout(const Duration(seconds: 10)));
      if (!_active(generation)) return;
      if (parsed == null ||
          parsed.text != version ||
          installed == null ||
          !parsed.newerThan(installed) ||
          !_assetNames(version).contains(name) ||
          release != Uri.parse('$_repo/releases/tag/$tag').toString() ||
          saved['uri'] !=
              Uri.parse('$_repo/releases/download/$tag/$name').toString()) {
        throw const FormatException();
      }
      final asset = AppReleaseAsset(
          version: version,
          name: name,
          uri: Uri.parse(saved['uri'] as String),
          releaseUri: Uri.parse(release),
          size: size,
          sha256: digest.toLowerCase(),
          assetId: id);
      final file = DownloadedAppUpdate(path);
      final valid = await platform
          .validateDownloaded(asset, file)
          .timeout(const Duration(seconds: 30));
      if (!_active(generation)) return;
      if (!valid) throw const FormatException();
      _candidate = asset;
      _downloaded = file;
      _releaseAvailable = true;
      _progress = 1;
      _phase = AppUpdatePhase.ready;
      _status = 'Verified update is ready. ${platform.guidance}';
    } catch (_) {
      if (!_active(generation)) return;
      try {
        await _clearReady();
      } catch (_) {
        if (_active(generation)) {
          _status =
              'Saved update was ignored; its record could not be cleared.';
        }
      }
    }
  }

  void _fail(String message) {
    if (_disposed) return;
    _phase = AppUpdatePhase.error;
    _status = message;
    _emit();
  }

  @override
  void dispose() {
    if (_disposed) return;
    cancel();
    _disposed = true;
    _timer?.cancel();
    _client.close(force: true);
    super.dispose();
  }
}

class _ReleaseApiRateLimited implements Exception {
  const _ReleaseApiRateLimited();
}

class _Version {
  _Version(this.parts, this.text);
  final List<int> parts;
  final String text;
  static _Version? parse(String value) {
    final match = RegExp(
            r'^v?(0|[1-9][0-9]*)\.(0|[1-9][0-9]*)\.(0|[1-9][0-9]*)(?:\+[0-9A-Za-z-]+(?:\.[0-9A-Za-z-]+)*)?$')
        .firstMatch(value);
    if (match == null || match.end != value.length) return null;
    final parts = [for (var i = 1; i <= 3; i++) int.tryParse(match.group(i)!)];
    if (parts.any((part) => part == null)) return null;
    return _Version(parts.cast<int>(), '${match[1]}.${match[2]}.${match[3]}');
  }

  bool newerThan(_Version other) {
    for (var i = 0; i < 3; i++) {
      if (parts[i] != other.parts[i]) return parts[i] > other.parts[i];
    }
    return false;
  }
}
