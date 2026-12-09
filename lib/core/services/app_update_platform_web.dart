import 'package:web/web.dart' as web;
import 'app_update_contract.dart';

AppUpdatePlatform createAppUpdatePlatform() => WebAppUpdatePlatform();

class WebAppUpdatePlatform implements AppUpdatePlatform {
  @override
  String get platform => 'web';
  @override
  String? get cpu => null;
  @override
  bool get canDownload => false;
  @override
  bool get canInstall => false;
  @override
  String get actionLabel => 'Reload deployed app';
  @override
  String get guidance =>
      'Reload to use the version deployed by your site administrator. A GitHub ZIP does not update this website.';
  @override
  Future<DownloadedAppUpdate> download(AppReleaseAsset asset,
          {required void Function(int, int) onProgress}) async =>
      throw UnsupportedError(guidance);
  @override
  Future<void> cancelDownload() async {}
  @override
  Future<bool> validateDownloaded(
          AppReleaseAsset asset, DownloadedAppUpdate downloaded) async =>
      false;
  @override
  Future<AppUpdateHandoff> handoff(
      AppReleaseAsset? asset, DownloadedAppUpdate? downloaded) async {
    web.window.location.reload();
    return AppUpdateHandoff.reloaded;
  }
}
