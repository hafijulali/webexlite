@TestOn('vm && !windows')
library;

import 'dart:io';

import 'package:flutter_test/flutter_test.dart';

// Run the actual workflow shell steps against filesystem fixtures, not copies
// of the packaging implementation.
String stepScript(String name) {
  final workflow = File('.github/workflows/ci.yaml').readAsStringSync();
  final match = RegExp(
    '      - name: ${RegExp.escape(name)}\\n[\\s\\S]*?        run: \\|\\n'
    r'((?:          .*\n|\n)+)',
  ).firstMatch(workflow);
  if (match == null) throw StateError('Missing workflow script: $name');
  return match.group(1)!.split('\n').map((line) {
    return line.startsWith('          ') ? line.substring(10) : line;
  }).join('\n');
}

void main() {
  late Directory fixture;

  setUp(() {
    fixture = Directory.systemTemp.createTempSync('release workflow fixture ');
    File('${fixture.path}/pubspec.yaml')
        .writeAsStringSync('name: sample_app\nversion: 1.2.3+42\n');
  });
  tearDown(() => fixture.deleteSync(recursive: true));

  Future<ProcessResult> runStep(String name,
          {Map<String, String> environment = const {}}) =>
      Process.run('bash', ['-e', '-o', 'pipefail', '-c', stepScript(name)],
          workingDirectory: fixture.path,
          environment: {
            'APP_NAME': 'sample_app',
            'APP_VERSION': '1.2.3',
            'GITHUB_OUTPUT': '${fixture.path}/outputs',
            'GITHUB_REF_TYPE': 'branch',
            'GITHUB_REF_NAME': 'next',
            ...environment,
          });

  void put(String path, [String contents = 'fixture']) {
    final file = File('${fixture.path}/$path');
    file.parent.createSync(recursive: true);
    file.writeAsStringSync(contents);
  }

  test('metadata reads the project and excludes the build number', () async {
    final result = await runStep('Read release metadata');
    expect(result.exitCode, 0, reason: '${result.stdout}${result.stderr}');
    expect(File('${fixture.path}/outputs').readAsStringSync(),
        'app_name=sample_app\napp_version=1.2.3\n');
  });

  test('metadata rejects mismatched tags and unsafe filenames', () async {
    final mismatch = await runStep('Read release metadata', environment: {
      'GITHUB_REF_TYPE': 'tag',
      'GITHUB_REF_NAME': 'v9.9.9',
    });
    expect(mismatch.exitCode, isNot(0));
    File('${fixture.path}/pubspec.yaml')
        .writeAsStringSync('name: ../unsafe\nversion: 1.2.3\n');
    expect((await runStep('Read release metadata')).exitCode, isNot(0));
  });

  test('web configuration permits only the public OAuth client ID', () async {
    final result = await runStep('Configure app environment', environment: {
      'PLATFORM': 'web',
      'APP_ENV': 'CLIENT_ID=public-id\nCLIENT_SECRET=private-secret\n'
          'ACCESS_TOKEN=private-token\nREFRESH_TOKEN=private-refresh\n',
    });
    expect(result.exitCode, 0, reason: '${result.stdout}${result.stderr}');
    final contents = File('${fixture.path}/.env').readAsStringSync();
    expect(contents, contains('CLIENT_ID=public-id'));
    expect(contents, isNot(contains('private-')));
    expect(contents, isNot(contains('ACCESS_TOKEN')));
    expect(contents, isNot(contains('REFRESH_TOKEN')));
  });

  test('Android assets have real generic filenames and matching contents',
      () async {
    for (final abi in ['arm64-v8a', 'armeabi-v7a', 'x86_64']) {
      put('build/app/outputs/flutter-apk/app-$abi-release.apk', abi);
    }
    final result = await runStep('Package Android');
    expect(result.exitCode, 0, reason: '${result.stdout}${result.stderr}');
    for (final entry in {
      'arm64': 'arm64-v8a',
      'armv7': 'armeabi-v7a',
      'x64': 'x86_64',
    }.entries) {
      expect(
          File('${fixture.path}/dist/sample_app-1.2.3-android-${entry.key}.apk')
              .readAsStringSync(),
          entry.value);
    }
    expect(Directory('${fixture.path}/dist').listSync(), hasLength(3));
  });

  test('missing Android output fails instead of publishing partial assets',
      () async {
    put('build/app/outputs/flutter-apk/app-arm64-v8a-release.apk');
    expect((await runStep('Package Android')).exitCode, isNot(0));
  });

  test('Linux archive includes its runtime libraries and data', () async {
    put('build/linux/x64/release/bundle/sample_app');
    put('build/linux/x64/release/bundle/lib/libflutter_linux_gtk.so');
    put('build/linux/x64/release/bundle/data/flutter_assets/AssetManifest.bin');
    final result = await runStep('Package Linux');
    expect(result.exitCode, 0, reason: '${result.stdout}${result.stderr}');
    final contents = await Process.run('tar',
        ['-tzf', '${fixture.path}/dist/sample_app-1.2.3-linux-x64.tar.gz']);
    expect(contents.exitCode, 0);
    expect(contents.stdout, contains('./lib/libflutter_linux_gtk.so'));
    expect(
        contents.stdout, contains('./data/flutter_assets/AssetManifest.bin'));
  });

  test('web archive contains the deployable site without diagnostics',
      () async {
    put('.artifacts/releases/web/unique-build/bundle/index.html');
    put('.artifacts/releases/web/unique-build/bundle/main.dart.js');
    put('.artifacts/releases/web/unique-build/symbols/private.symbols');
    final result = await runStep('Package Web');
    expect(result.exitCode, 0, reason: '${result.stdout}${result.stderr}');
    final contents = await Process.run(
        'unzip', ['-Z1', '${fixture.path}/dist/sample_app-1.2.3-web-any.zip']);
    expect(contents.exitCode, 0);
    expect(contents.stdout, contains('index.html'));
    expect(contents.stdout, isNot(contains('bundle/')));
    expect(contents.stdout, isNot(contains('private.symbols')));
  });
}
