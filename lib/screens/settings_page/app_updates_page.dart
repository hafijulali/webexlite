import '../../core/theme/material_compat.dart';
import 'package:flutter/foundation.dart' show kReleaseMode;
import 'package:packer/widgets/app_bar.dart';
import 'package:packer/utils/package_utils.dart';
import 'package:url_launcher/url_launcher_string.dart';
import '../../core/constants/constants.dart';

import '../../core/services/app_update_contract.dart';
import '../../core/services/app_update_controller.dart';

class AppUpdatesPage extends StatefulWidget {
  const AppUpdatesPage({super.key, required this.updates});

  final AppUpdateController updates;

  @override
  State<AppUpdatesPage> createState() => _AppUpdatesPageState();
}

class _AppUpdatesPageState extends State<AppUpdatesPage> {
  late final _installed = Future.wait([getAppVersion(), getAppBuildNumber()]);
  bool _saving = false;
  bool _confirming = false;

  Future<void> _run(Future<void> Function() operation) async {
    try {
      await operation();
    } catch (_) {
      if (mounted) {
        ScaffoldMessenger.of(context).showSnackBar(const SnackBar(
            content: Text('Could not complete the update action. Try again.')));
      }
    }
  }

  Future<void> _save(Future<void> Function() operation) async {
    setState(() => _saving = true);
    try {
      await _run(operation);
    } finally {
      if (mounted) setState(() => _saving = false);
    }
  }

  String _handoffExplanation(AppUpdatePlatform platform) {
    return switch (platform.platform) {
      'android' =>
        'Open the Android installer for the downloaded update? Android may ask '
            'you to allow installs from this app. Installation requires your '
            'confirmation; WebexLite cannot install silently.',
      'ios' =>
        'Open the release page in your browser? This does not install an update. '
            'iOS installation must use a supported distribution method.',
      'web' =>
        'Reload WebexLite to load the latest deployed version? Finish any '
            'unsent work first. No installer will run.',
      _ =>
        'Show the downloaded update? You must open it and install it yourself. '
            'Automatic installation is unavailable until signing and updater '
            'support are configured.',
    };
  }

  Future<void> _confirmHandoff() async {
    if (_confirming) return;
    setState(() => _confirming = true);
    try {
      final platform = widget.updates.platform;
      final confirmed = await showDialog<bool>(
            context: context,
            builder: (context) => AlertDialog(
              title: Text(platform.actionLabel),
              scrollable: true,
              content: Text(_handoffExplanation(platform)),
              actions: [
                TextButton(
                    onPressed: () => Navigator.of(context).pop(false),
                    child: const Text('Cancel')),
                FilledButton(
                    key: const ValueKey('updates-confirm-handoff'),
                    onPressed: () => Navigator.of(context).pop(true),
                    child: const Text('Continue')),
              ],
            ),
          ) ??
          false;
      if (!confirmed || !mounted) return;
      await _run(() async {
        final result = await widget.updates.handoff();
        if (!mounted || result == null) return;
        final message = switch (result) {
          AppUpdateHandoff.installerOpened =>
            'Installer opened. Follow Android’s prompts to finish installing.',
          AppUpdateHandoff.permissionRequired =>
            'Allow installation in Android settings, then try Install update again. '
                'Your permission is required.',
          AppUpdateHandoff.downloadRevealed =>
            'Download shown. Open the file to install the update manually.',
          AppUpdateHandoff.browserOpened =>
            'Release page opened. Follow its supported installation instructions.',
          AppUpdateHandoff.reloaded => 'Reloading WebexLite.',
          AppUpdateHandoff.unsupported =>
            'This update action is unavailable on this device.',
        };
        ScaffoldMessenger.of(context)
            .showSnackBar(SnackBar(content: Text(message)));
      });
    } finally {
      if (mounted) setState(() => _confirming = false);
    }
  }

  String _status(AppUpdateController updates) =>
      updates.status ??
      switch (updates.phase) {
        AppUpdatePhase.idle => 'Check whether a newer version is available.',
        AppUpdatePhase.checking => 'Checking for updates…',
        AppUpdatePhase.current => 'WebexLite is up to date.',
        AppUpdatePhase.available => 'An update is available.',
        AppUpdatePhase.downloading => 'Downloading update…',
        AppUpdatePhase.ready => 'Your update is ready.',
        AppUpdatePhase.unsupported =>
          'Updates are unavailable for this platform.',
        AppUpdatePhase.error => 'Could not check for updates. Try again.',
      };

  @override
  Widget build(BuildContext context) => AnimatedBuilder(
        animation: widget.updates,
        builder: (context, _) {
          final updates = widget.updates;
          final busy = updates.phase == AppUpdatePhase.checking ||
              updates.phase == AppUpdatePhase.downloading ||
              _confirming;
          final available = updates.phase == AppUpdatePhase.available;
          final ready = updates.phase == AppUpdatePhase.ready;
          final progress = updates.progress?.clamp(0.0, 1.0);
          return Scaffold(
            appBar: PackerAppBar(
              leading: const BackButton(),
              actions: const [],
              center: const Text('About'),
            ),
            body: ListView(
              padding: const EdgeInsets.all(16),
              children: [
                FutureBuilder<List<String>>(
                  future: _installed,
                  builder: (context, snapshot) {
                    final version = snapshot.data;
                    return ListTile(
                      contentPadding: EdgeInsets.zero,
                      title: const Text('Installed version'),
                      subtitle: Text(version == null
                          ? (snapshot.hasError ? 'Unavailable' : 'Loading…')
                          : '${version[0]} (build ${version[1]})'),
                    );
                  },
                ),
                ListTile(
                  contentPadding: EdgeInsets.zero,
                  title: const Text('Project website'),
                  trailing: const Icon(Icons.open_in_new),
                  onTap: () => _run(() async {
                    await launchUrlString(Constants().appCodebase);
                  }),
                ),
                const Divider(height: 32),
                SwitchListTile(
                  key: const ValueKey('updates-auto-check'),
                  contentPadding: EdgeInsets.zero,
                  title: const Text('Check for updates automatically'),
                  subtitle: const Text(
                      'Check for a new version when the app starts.'),
                  value: updates.automaticChecks,
                  onChanged: _saving
                      ? null
                      : (value) =>
                          _save(() => updates.setAutomaticChecks(value)),
                ),
                SwitchListTile(
                  key: const ValueKey('updates-auto-download'),
                  contentPadding: EdgeInsets.zero,
                  title: const Text('Download updates automatically'),
                  subtitle: Text(updates.platform.canDownload
                      ? 'Download available updates. Installation still requires your action.'
                      : switch (updates.platform.platform) {
                          'web' =>
                            'Updates are deployed by your site administrator. Reload to use the deployed version.',
                          'ios' =>
                            'Use the App Store, TestFlight, or your organization’s installation method.',
                          _ =>
                            'Automatic downloads are unavailable for this device.',
                        }),
                  value: updates.platform.canDownload &&
                      updates.automaticDownloads,
                  onChanged: _saving || !updates.platform.canDownload
                      ? null
                      : (value) =>
                          _save(() => updates.setAutomaticDownloads(value)),
                ),
                const Divider(height: 32),
                if (!kReleaseMode) ...[
                  const Text(
                      'Automatic checks are paused in debug builds. Use Check for updates.'),
                  const SizedBox(height: 16),
                ],
                Semantics(liveRegion: true, child: Text(_status(updates))),
                if (updates.candidate != null && (available || ready)) ...[
                  const SizedBox(height: 12),
                  Text('Version ${updates.candidate!.version}'),
                ],
                const SizedBox(height: 16),
                if (updates.phase == AppUpdatePhase.downloading) ...[
                  LinearProgressIndicator(
                    value: progress,
                    semanticsLabel: 'Update download progress',
                  ),
                  const SizedBox(height: 8),
                  TextButton(
                    key: const ValueKey('updates-cancel'),
                    onPressed: updates.cancel,
                    child: const Text('Cancel download'),
                  ),
                  const SizedBox(height: 16),
                ],
                if (available && updates.platform.canDownload) ...[
                  FilledButton(
                    key: const ValueKey('updates-download'),
                    onPressed: busy ? null : () => _run(updates.download),
                    child: const Text('Download update'),
                  ),
                  const SizedBox(height: 12),
                ],
                if (ready || (available && !updates.platform.canDownload)) ...[
                  FilledButton(
                    key: const ValueKey('updates-handoff'),
                    onPressed: busy ? null : _confirmHandoff,
                    child: Text(updates.platform.actionLabel),
                  ),
                  const SizedBox(height: 12),
                ],
                OutlinedButton(
                  key: const ValueKey('updates-check'),
                  onPressed: busy ? null : () => _run(() => updates.check()),
                  child: Text(updates.phase == AppUpdatePhase.error
                      ? 'Retry check for updates'
                      : 'Check for updates'),
                ),
                const SizedBox(height: 16),
                Text(updates.platform.guidance),
              ],
            ),
          );
        },
      );
}
