/// GitHub release updates are device-wide and never carry Webex credentials.
class AppReleaseAsset {
  const AppReleaseAsset({
    required this.version,
    required this.name,
    required this.uri,
    required this.releaseUri,
    required this.size,
    required this.sha256,
    required this.assetId,
  });
  final String version;
  final String name;
  final Uri uri;
  final Uri releaseUri;
  final int size;
  final String sha256;
  final int assetId;
}

class DownloadedAppUpdate {
  const DownloadedAppUpdate(this.path);
  final String path;
}

enum AppUpdateHandoff {
  installerOpened,
  permissionRequired,
  downloadRevealed,
  browserOpened,
  reloaded,
  unsupported,
}

abstract class AppUpdatePlatform {
  String get platform;
  String? get cpu;
  bool get canDownload;
  bool get canInstall;
  String get actionLabel;
  String get guidance;

  Future<DownloadedAppUpdate> download(AppReleaseAsset asset,
      {required void Function(int received, int total) onProgress});
  Future<void> cancelDownload();
  Future<bool> validateDownloaded(
          AppReleaseAsset asset, DownloadedAppUpdate downloaded) async =>
      false;
  Future<AppUpdateHandoff> handoff(
      AppReleaseAsset? asset, DownloadedAppUpdate? downloaded);
}
