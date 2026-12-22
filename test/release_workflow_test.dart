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
  const currentSource = 'aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa';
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
            'APP_FULL_VERSION': '1.2.3+42',
            'PLATFORM': 'linux',
            'RUNNER_TEMP': fixture.path,
            'GITHUB_OUTPUT': '${fixture.path}/outputs',
            'GITHUB_REF_TYPE': 'branch',
            'GITHUB_REF_NAME': 'next',
            'GITHUB_EVENT_NAME': 'push',
            'GITHUB_SHA': currentSource,
            'GH_REPO': 'fixture/repository',
            'EVENT_DELETED': 'false',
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
        'app_name=sample_app\napp_version=1.2.3\napp_full_version=1.2.3+42\n');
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

  Future<String> commitVersion(String version) async {
    File('${fixture.path}/pubspec.yaml')
        .writeAsStringSync('name: sample_app\nversion: $version\n');
    for (final args in [
      ['init', '-q'],
      ['add', 'pubspec.yaml'],
      [
        '-c',
        'user.name=Fixture',
        '-c',
        'user.email=fixture@example.invalid',
        'commit',
        '--allow-empty',
        '-qm',
        version.isEmpty ? 'Missing version fixture' : version
      ],
    ]) {
      final result =
          await Process.run('git', args, workingDirectory: fixture.path);
      expect(result.exitCode, 0, reason: '${result.stdout}${result.stderr}');
    }
    final result = await Process.run('git', ['rev-parse', 'HEAD'],
        workingDirectory: fixture.path);
    return (result.stdout as String).trim();
  }

  Future<String> releaseDecision(Map<String, String> environment) async {
    final result =
        await runStep('Decide whether to release', environment: environment);
    expect(result.exitCode, 0, reason: '${result.stdout}${result.stderr}');
    return File('${fixture.path}/outputs').readAsStringSync();
  }

  test('branch pushes release whenever the pubspec version changes', () async {
    final before = await commitVersion('1.2.2+41');
    await commitVersion('1.2.3+42');
    expect(await releaseDecision({'PREVIOUS_SHA': before}),
        'release_requested=true\n');
  });

  test('unchanged versions skip automatic release but build bumps release',
      () async {
    final before = await commitVersion('1.2.3+41');
    expect(await releaseDecision({'PREVIOUS_SHA': before}),
        'release_requested=false\n');
    File('${fixture.path}/outputs').deleteSync();
    await commitVersion('1.2.3+42');
    expect(await releaseDecision({'PREVIOUS_SHA': before}),
        'release_requested=true\n');
  });

  test('manual builds refresh the current version without a commit', () async {
    expect(await releaseDecision({'GITHUB_EVENT_NAME': 'workflow_dispatch'}),
        'release_requested=true\n');
  });

  test('unknown pre-push commits fail closed instead of publishing', () async {
    await commitVersion('1.2.3+42');
    final result = await runStep('Decide whether to release', environment: {
      'PREVIOUS_SHA': '1111111111111111111111111111111111111111',
    });
    expect(result.exitCode, isNot(0));
    expect(File('${fixture.path}/outputs').existsSync(), isFalse);
  });

  test('pre-push commits without a readable version fail closed', () async {
    final before = await commitVersion('');
    await commitVersion('1.2.3+42');
    final result = await runStep('Decide whether to release',
        environment: {'PREVIOUS_SHA': before});
    expect(result.exitCode, isNot(0));
    expect(File('${fixture.path}/outputs').existsSync(), isFalse);
  });

  test('deleted branches and tags never request releases or run build jobs',
      () async {
    for (final ref in ['branch', 'tag']) {
      expect(
          await releaseDecision({
            'EVENT_DELETED': 'true',
            'GITHUB_REF_TYPE': ref,
            'GITHUB_REF_NAME': ref == 'tag' ? 'v1.2.3' : 'next',
          }),
          'release_requested=false\n');
      File('${fixture.path}/outputs').deleteSync();
    }
    final workflow = File('.github/workflows/ci.yaml').readAsStringSync();
    expect(
        workflow, contains('  setup:\n    if: \${{ !github.event.deleted }}'));
    final buildGate = workflow
        .split('\n  build:\n')
        .last
        .split('\n')
        .firstWhere((line) => line.trimLeft().startsWith('if:'));
    expect(buildGate, contains('!github.event.deleted'));
    expect(
        buildGate, contains("needs.setup.outputs.release_requested == 'true'"));
  });

  test('version tags and first pushes release but untrusted events do not',
      () async {
    for (final environment in [
      {'GITHUB_REF_TYPE': 'tag', 'GITHUB_REF_NAME': 'v1.2.3'},
      {'PREVIOUS_SHA': '0000000000000000000000000000000000000000'},
    ]) {
      expect(await releaseDecision(environment), 'release_requested=true\n');
      File('${fixture.path}/outputs').deleteSync();
    }
    for (final environment in [
      {'GITHUB_EVENT_NAME': 'pull_request'},
      {'GITHUB_EVENT_NAME': 'workflow_dispatch', 'GITHUB_REF_NAME': 'feature'},
    ]) {
      expect(await releaseDecision(environment), 'release_requested=false\n');
      File('${fixture.path}/outputs').deleteSync();
    }
  });

  test('each successful platform publishes without an aggregate build gate',
      () {
    final workflow = File('.github/workflows/ci.yaml').readAsStringSync();
    expect(workflow, contains('fail-fast: false'));
    expect(workflow, isNot(contains('needs: [setup, build]')));
    expect(workflow, isNot(contains('actions/download-artifact')));
    expect(
        workflow, contains("needs.setup.outputs.release_requested == 'true'"));
    expect(workflow, contains("github.event_name == 'workflow_dispatch'"));
    expect(
        workflow,
        contains(
            r'${{ matrix.platform }}-${{ needs.setup.outputs.release_requested }}'));
  });

  test('only the Android Linux runner builds release packages', () {
    final workflow = File('.github/workflows/ci.yaml').readAsStringSync();
    expect(workflow,
        contains('- platform: android\n            os: ubuntu-latest'));
    expect(
        RegExp(r'^\s*- platform: (\w+)$', multiLine: true)
            .allMatches(workflow)
            .map((match) => match.group(1)),
        ['android']);
  });

  test('macOS artifact builds disable certificate signing only for that build',
      () async {
    put('bin/make', r'''#!/usr/bin/env bash
printf '%s\n' "$*" > "$BUILD_CALLS"
printf 'allowed=%s\nrequired=%s\n' "${FLUTTER_XCODE_CODE_SIGNING_ALLOWED:-}" "${FLUTTER_XCODE_CODE_SIGNING_REQUIRED:-}" >> "$BUILD_CALLS"
''');
    await Process.run('chmod', ['+x', '${fixture.path}/bin/make']);
    final calls = File('${fixture.path}/build-calls');
    for (final platform in ['macos', 'linux', 'ios', 'android', 'web']) {
      final result = await runStep('Build native or web release', environment: {
        'PATH': '${fixture.path}/bin:${Platform.environment['PATH']}',
        'PLATFORM': platform,
        'BUILD_CALLS': calls.path,
      });
      expect(result.exitCode, 0, reason: '${result.stdout}${result.stderr}');
      final target = platform == 'android' ? 'apk' : platform;
      expect(
          calls.readAsStringSync(),
          'build-$target BUILD_ARGS=--no-pub\n'
          'allowed=${platform == 'macos' ? 'NO' : ''}\n'
          'required=${platform == 'macos' ? 'NO' : ''}\n');
    }
  });

  test('publishing creates or reuses a version release and replaces assets',
      () async {
    put('dist/sample_app-1.2.3-linux-x64.tar.gz');
    put('bin/gh', r'''#!/usr/bin/env bash
printf '%s\n' "$*" >> "$GH_CALLS"
if [[ "$1" == api ]]; then
  if [[ "$2" == */git/ref/heads/* ]]; then
    printf '%s\n' "${GH_HEAD:-$GITHUB_SHA}"
  else
    printf '%s\n' "${GH_COMPARE:-identical}"
  fi
  exit 0
fi
case "$2" in
  # Existing releases in this fixture have no platform assets/provenance yet.
  view) [[ -f release-created ]] ;;
  create) touch release-created; [[ "$GH_MODE" != race ]] ;;
  # Accept the source reservation, then exercise package upload failure itself.
  upload) [[ "$GH_MODE" != upload-failure || "$4" != dist/* ]] ;;
  *) exit 1 ;;
esac
''');
    await Process.run('chmod', ['+x', '${fixture.path}/bin/gh']);
    for (final mode in ['new', 'existing', 'race', 'upload-failure']) {
      final marker = File('${fixture.path}/release-created');
      if (marker.existsSync()) marker.deleteSync();
      if (mode == 'existing') marker.writeAsStringSync('existing release');
      final calls = File('${fixture.path}/gh-calls');
      if (calls.existsSync()) calls.deleteSync();
      final result = await runStep('Publish platform packages', environment: {
        'PATH': '${fixture.path}/bin:${Platform.environment['PATH']}',
        'GH_CALLS': calls.path,
        'GH_MODE': mode,
      });
      expect(result.exitCode, mode == 'upload-failure' ? isNot(0) : 0,
          reason: '$mode: ${result.stdout}${result.stderr}');
      final commands = calls.readAsStringSync();
      expect(commands, contains('release view v1.2.3'));
      expect(
          commands,
          contains(
              'release upload v1.2.3 dist/sample_app-1.2.3-linux-x64.tar.gz --clobber'));
      if (mode == 'existing') {
        expect(commands, isNot(contains('release create')));
      } else {
        expect(commands,
            contains('release create v1.2.3 --target $currentSource'));
      }
    }
  });

  test('stale manual refreshes cannot create releases or replace assets',
      () async {
    put('bin/gh', r'''#!/usr/bin/env bash
printf '%s\n' "$*" >> "$GH_CALLS"
[[ "$1" == api && "$2" == */git/ref/heads/* ]] || exit 1
echo newer-commit
''');
    await Process.run('chmod', ['+x', '${fixture.path}/bin/gh']);
    final calls = File('${fixture.path}/gh-calls');
    final result = await runStep('Publish platform packages', environment: {
      'PATH': '${fixture.path}/bin:${Platform.environment['PATH']}',
      'GH_CALLS': calls.path,
      'GITHUB_EVENT_NAME': 'workflow_dispatch',
    });
    expect(result.exitCode, 0, reason: '${result.stdout}${result.stderr}');
    expect(calls.readAsStringSync(), contains('git/ref/heads/next'));
    expect(calls.readAsStringSync(), isNot(contains('release create')));
    expect(calls.readAsStringSync(), isNot(contains('release upload')));
  });

  test('a following code-only push cannot silence an automatic version release',
      () async {
    final beforeVersionBump = await commitVersion('1.2.2+41');
    final versionBump = await commitVersion('1.2.3+42');
    final codeOnlyPush = await commitVersion('1.2.3+42');
    expect(await releaseDecision({'PREVIOUS_SHA': versionBump}),
        'release_requested=false\n');
    File('${fixture.path}/outputs').deleteSync();
    expect(await releaseDecision({'PREVIOUS_SHA': beforeVersionBump}),
        'release_requested=true\n');
    put('dist/sample_app-1.2.3-linux-x64.tar.gz');
    put('bin/gh', r'''#!/usr/bin/env bash
printf '%s\n' "$*" >> "$GH_CALLS"
if [[ "$1" == api ]]; then
  case "$2" in
    */git/ref/heads/*) echo "$REMOTE_HEAD" ;;
    */contents/pubspec.yaml*) printf 'version: %s\n' "$REMOTE_VERSION" ;;
    */compare/"$GITHUB_SHA"...*) echo "$REMOTE_RELATION" ;;
    */compare/*) echo identical ;;
    *) exit 1 ;;
  esac
  exit 0
fi
[[ "$2" == view || "$2" == upload ]]
''');
    await Process.run('chmod', ['+x', '${fixture.path}/bin/gh']);
    final calls = File('${fixture.path}/gh-calls');
    for (final scenario in [
      ['push', '1.2.3+42', 'ahead', 'publish'],
      ['workflow_dispatch', '1.2.3+42', 'ahead', 'skip'],
      ['push', '1.2.3+43', 'ahead', 'skip'],
      ['push', '1.2.3+42', 'diverged', 'skip'],
    ]) {
      if (calls.existsSync()) calls.deleteSync();
      final result = await runStep('Publish platform packages', environment: {
        'PATH': '${fixture.path}/bin:${Platform.environment['PATH']}',
        'GH_CALLS': calls.path,
        'GITHUB_SHA': versionBump,
        'GITHUB_EVENT_NAME': scenario[0],
        'REMOTE_HEAD': codeOnlyPush,
        'REMOTE_VERSION': scenario[1],
        'REMOTE_RELATION': scenario[2],
      });
      expect(result.exitCode, 0,
          reason: '$scenario: ${result.stdout}${result.stderr}');
      expect(calls.readAsStringSync().contains('release upload'),
          scenario[3] == 'publish',
          reason: '$scenario');
      expect(calls.readAsStringSync(), isNot(contains('release create')));
    }
  });

  test('only current or descendant revisions can refresh existing tags',
      () async {
    put('dist/sample_app-1.2.3-linux-x64.tar.gz');
    put('bin/gh', r'''#!/usr/bin/env bash
printf '%s\n' "$*" >> "$GH_CALLS"
if [[ "$1" == api ]]; then
  if [[ "$2" == */git/ref/heads/* ]]; then
    echo "$GITHUB_SHA"
  else
    echo "$GH_COMPARE"
  fi
  exit 0
fi
[[ "$2" == view || "$2" == upload ]]
''');
    await Process.run('chmod', ['+x', '${fixture.path}/bin/gh']);
    final calls = File('${fixture.path}/gh-calls');
    for (final relation in ['identical', 'ahead', 'behind', 'diverged']) {
      if (calls.existsSync()) calls.deleteSync();
      final result = await runStep('Publish platform packages', environment: {
        'PATH': '${fixture.path}/bin:${Platform.environment['PATH']}',
        'GH_CALLS': calls.path,
        'GH_COMPARE': relation,
      });
      final allowed = relation == 'identical' || relation == 'ahead';
      expect(result.exitCode, allowed ? 0 : isNot(0), reason: relation);
      final commands = calls.readAsStringSync();
      expect(commands, contains('compare/v1.2.3...$currentSource'));
      expect(commands.contains('release upload'), allowed);
      expect(commands, isNot(contains('release create')));
    }
  });

  test('only Android releases can use the pinned public OAuth pair', () async {
    for (final name in [
      'public_build_config.py',
      'public_build_config_test.py'
    ]) {
      final path = 'tool/$name';
      put(path, File(path).readAsStringSync());
    }
    final result =
        await runStep('Configure public app environment', environment: {
      'APP_ENV': 'CLIENT_ID=fixture-id\nCLIENT_SECRET=synthetic-private-value',
    });
    expect(result.exitCode, isNot(0));
    expect(result.stderr, contains('does not match the approved release'));
    expect(result.stderr, isNot(contains('synthetic-private-value')));
    expect(File('${fixture.path}/.env').existsSync(), isFalse);

    final github = File('.github/workflows/ci.yaml').readAsStringSync();
    expect('secrets.ENV'.allMatches(github), hasLength(1));
    expect(github, contains('public_build_config.py audit-android dist/*'));
    expect(github.indexOf('public_build_config.py audit-android dist/*'),
        lessThan(github.indexOf('Upload executable packages')));
    expect(github, contains("app_version != '0.2.10'"));
    expect(github, contains("app_version != '0.2.12'"));
    expect(github, contains("branches: [next]\n    tags: ['v*']"));
  });

  test('GitLab Pages normalizes ENV and audits the public bundle', () async {
    final gitlab = File('.gitlab-ci.yml').readAsStringSync();
    expect(
        gitlab,
        contains(
            r'$CI_PIPELINE_SOURCE == "push" && $CI_COMMIT_BRANCH == "next"'));
    expect(
        gitlab,
        contains(
            r"""if: &version_tag_push '$CI_PIPELINE_SOURCE == "push" && $CI_COMMIT_TAG =~ /^v[0-9]+\.[0-9]+\.[0-9]+$/'"""));
    expect(gitlab, contains('flutter test --no-pub'));
    final pages = gitlab.split('\npublish-pages:\n').last;
    expect(
        pages,
        contains('stage: deploy\n  rules:\n    - if: *version_tag_push\n'
            '    - if: *pages_release_rebuild\n  pages: true'));
    expect(
        gitlab,
        contains(
            r'$CI_PIPELINE_SOURCE == "api" && $CI_COMMIT_BRANCH == "next" && $PAGES_RELEASE == "v0.2.13"'));
    expect(pages, contains(r'git archive "$release_commit"'));
    final setup = pages
        .split('    - |\n')[1]
        .split('\n    - flutter pub get')[0]
        .split('\n')
        .map((line) => line.replaceFirst(RegExp(r'^ {6}'), ''))
        .join('\n');
    put('tool/public_build_config.py',
        File('tool/public_build_config.py').readAsStringSync());
    Future<ProcessResult> pagesConfig(String input, String afterSetup) =>
        Process.run('bash', ['-e', '-c', '$setup\n$afterSetup'],
            workingDirectory: fixture.path,
            environment: {
              'CI_PIPELINE_SOURCE': 'push',
              'CI_PROJECT_DIR': fixture.path,
              'ENV': input,
            });

    const privateFields = 'CLIENT_SECRET=private-marker\nOTHER=extra-marker\n';
    const publicConfig = 'CLIENT_ID=fixture-id\nCLIENT_SECRET=\n';
    final config = File('${fixture.path}/.env');
    final audit = pages.trimRight().split('\n').last.substring(6);
    for (final quotedId in ['"fixture-id"', "'fixture-id'"]) {
      final result = await pagesConfig('CLIENT_ID=$quotedId\n$privateFields',
          'mkdir -p public/assets\ncp .env public/assets/.env\n$audit');
      expect(result.exitCode, 0, reason: '${result.stdout}${result.stderr}');
      expect(config.readAsStringSync(), publicConfig);
      expect('${result.stdout}${result.stderr}', isNot(contains('-marker')));
    }
    final rejected = await pagesConfig(
        'CLIENT_ID="fixture-id"\n$privateFields',
        'printf "%s" "private-marker" >> public/assets/.env\n$audit');
    expect(rejected.exitCode, isNot(0));
    expect(rejected.stderr, contains('approved public configuration'));
    expect(rejected.stderr, isNot(contains('private-marker')));
    expect(pages, contains('flutter pub get --enforce-lockfile'));
    expect(
        pages,
        contains(
            r'flutter build web --no-pub --wasm -O4 --release --base-href "/${CI_PROJECT_NAME}/" --output "$CI_PROJECT_DIR/public"'));
    expect(
        pages,
        endsWith(r'    - python3 "$config_tool" audit "$CI_PROJECT_DIR/public"'
            '\n'));
    expect(
        gitlab,
        isNot(matches(RegExp(r'^\s*(artifacts|release|include|trigger):',
            multiLine: true))));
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

  test('Android audit pins a compatible verifier and the historical signer',
      () async {
    const historical =
        'e3609a9b8a85b6ae17a605e2d182f9dabf24b71bfbf9155863aa93ebcfdc6fcd';
    put('dist/fixture.apk');
    put('bin/python3', '#!/bin/sh\nexit 0\n'); // Tested by the Python suite.
    put('sdk/build-tools/36.0.0/apksigner', r'''#!/bin/sh
printf 'Signer #1 certificate SHA-256 digest: %s\n' "$CERTIFICATE"
exit "$VERIFY_STATUS"
''');
    put('sdk/build-tools/37.0.0/apksigner', '''#!/bin/sh
printf 'V2 Signer: certificate SHA-256 digest: %s\n' '$historical'
''');
    final chmod = await Process.run('chmod', [
      '+x',
      '${fixture.path}/bin/python3',
      '${fixture.path}/sdk/build-tools/36.0.0/apksigner',
      '${fixture.path}/sdk/build-tools/37.0.0/apksigner',
    ]);
    expect(chmod.exitCode, 0);
    for (final (certificate, verifyStatus, allowed) in [
      (historical, '0', true),
      ('different-certificate', '0', false),
      (historical, '1', false),
    ]) {
      final result =
          await runStep('Verify public package configuration', environment: {
        'ANDROID_HOME': '${fixture.path}/sdk',
        'PATH': '${fixture.path}/bin:${Platform.environment['PATH']}',
        'CERTIFICATE': certificate,
        'VERIFY_STATUS': verifyStatus,
      });
      expect(result.exitCode, allowed ? 0 : isNot(0));
    }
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
