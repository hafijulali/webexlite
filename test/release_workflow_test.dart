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
            'GITHUB_ENV': '${fixture.path}/outputs',
            'GITHUB_REF_TYPE': 'tag',
            'GITHUB_REF_NAME': 'v1.2.3',
            'GITHUB_EVENT_NAME': 'push',
            'GITHUB_SHA': currentSource,
            'PACKAGE_SOURCE': currentSource,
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
        'APP_NAME=sample_app\nAPP_VERSION=1.2.3\n');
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

  test('one matrix builds all platforms before the tag publisher', () {
    final workflow = File('.github/workflows/ci.yaml').readAsStringSync();
    expect('matrix:'.allMatches(workflow), hasLength(1));
    for (final platform in [
      'android',
      'ios',
      'macos',
      'linux',
      'windows',
      'web'
    ]) {
      expect(workflow, contains('{platform: $platform,'));
    }
    expect(workflow, contains('needs: [test, build]'));
    expect(workflow, contains("github.ref_type == 'tag'"));
    expect(workflow, contains(r'--title "$tag"'));
    expect(workflow, isNot(contains('--clobber')));
    expect(workflow, isNot(contains('secrets.GH_PAT')));
  });

  Future<ProcessResult> publish({
    String existing = '',
    String relation = 'ahead',
  }) async {
    const prefix = 'sample_app-1.2.3-linux';
    put('packages/dist-linux/$prefix-source.sha', '$currentSource\n');
    put('packages/dist-linux/$prefix-x64.tar.gz', 'archive bytes');
    put('bin/gh', r'''#!/bin/bash
printf '%s\n' "$*" >> "$CALLS"
case "$1 $2" in
  'api '*) printf '%s\n' "$RELATION" ;;
  'release view')
    if [[ " $* " == *' --jq '* ]]; then
      printf '%b\n' "$EXISTING"
    elif [[ " $* " == *' --json '* ]]; then
      printf '{"assets":['
      separator=''
      for file in packages/dist-linux/*; do
        printf '%s{"name":"%s","digest":"sha256:%s"}' "$separator" "${file##*/}" "$(shasum -a 256 "$file" | cut -d' ' -f1)"
        separator=','
      done
      printf ']}\n'
    fi ;;
  'release upload'|'release edit') ;;
  *) exit 1 ;;
esac
''');
    await Process.run('chmod', ['+x', '${fixture.path}/bin/gh']);
    return runStep('Publish platform packages', environment: {
      'PATH': '${fixture.path}/bin:${Platform.environment['PATH']}',
      'CALLS': '${fixture.path}/gh-calls',
      'EXISTING': existing,
      'RELATION': relation,
    });
  }

  test('publisher adds a missing package and uses the tag as title', () async {
    final result = await publish();
    expect(result.exitCode, 0, reason: '${result.stdout}${result.stderr}');
    final calls = File('${fixture.path}/gh-calls').readAsStringSync();
    expect(calls, contains('release upload v1.2.3'));
    expect(calls, contains('release edit v1.2.3 --title v1.2.3'));
  });

  test('publisher preserves packages and refuses unknown provenance', () async {
    const prefix = 'sample_app-1.2.3-linux';
    final complete = await publish(
      existing: '$prefix-source.sha\n$prefix-x64.tar.gz',
    );
    expect(complete.exitCode, 0);
    final incomplete = await publish(existing: '$prefix-x64.tar.gz');
    expect(incomplete.exitCode, isNot(0));
    final unrelated = await publish(relation: 'diverged');
    expect(unrelated.exitCode, isNot(0));
    final calls = File('${fixture.path}/gh-calls').readAsStringSync();
    expect(calls, isNot(contains('release upload')));
  });

  test('manual preview publisher appends notes and refuses mismatched assets',
      () async {
    final workflow = File('.github/workflows/ci.yaml').readAsStringSync();
    expect(workflow, contains('!inputs.publish_previews'));
    expect(
        workflow,
        contains(
            "if: github.event_name == 'workflow_dispatch' && inputs.publish_previews && inputs.artifact_run != ''"));
    for (final entry in {'ios': 'arm64', 'web': 'any'}.entries) {
      final stem = 'packages/dist-${entry.key}/sample_app-1.2.3-${entry.key}';
      put('$stem-source.sha', '$currentSource\n');
      put('$stem-${entry.value}.zip', '${entry.key} fixture bytes');
    }
    put('notes', 'Existing notes\n');
    put('bin/python3', '#!/bin/bash\nexit 0\n');
    put('bin/unzip', r'''#!/bin/bash
if [[ "$1" == "-Z1" ]]; then
  echo 'Runner.app/Frameworks/App.framework/flutter_assets/.env'
else
  echo CLIENT_ID=fixture
fi
''');
    put('bin/gh', r'''#!/bin/bash
set -e
case "$1 $2" in
  'api '*) echo ahead ;;
  'release view')
    assets='[]'
    for file in published/*.zip; do
      [[ -f "$file" ]] || continue
      digest=$(shasum -a 256 "$file" | cut -d' ' -f1)
      assets=$(jq -c --arg name "${file##*/}" --arg digest "sha256:$digest" '. + [{name:$name,digest:$digest}]' <<< "$assets")
    done
    jq -n --rawfile body notes --argjson assets "$assets" '{body:$body,assets:$assets,isDraft:false,isPrerelease:false}' ;;
  'release upload')
    shift 3
    mkdir -p published
    for file in "$@"; do
      [[ ! -e "published/${file##*/}" ]]
      cp "$file" published/
    done ;;
  'release edit')
    [[ $# -eq 5 && "$4" == --notes-file ]]
    cp "$5" notes ;;
  *) exit 1 ;;
esac
''');
    final path = '${fixture.path}/bin';
    await Process.run(
        'chmod', ['+x', '$path/gh', '$path/python3', '$path/unzip']);
    Future<ProcessResult> preview() =>
        runStep('Publish iOS and web previews', environment: {
          'PATH': '$path:${Platform.environment['PATH']}',
          'ARTIFACT_RUN': '123',
        });

    final first = await preview();
    expect(first.exitCode, 0, reason: '${first.stdout}${first.stderr}');
    final notes = File('${fixture.path}/notes').readAsStringSync();
    expect(notes, startsWith('Existing notes\n\n\n### Previews'));
    expect(notes, contains(currentSource));
    final retry = await preview();
    expect(retry.exitCode, 0, reason: '${retry.stdout}${retry.stderr}');
    expect(File('${fixture.path}/notes').readAsStringSync(), notes);
    put('published/sample_app-1.2.3-web-any-preview.zip', 'conflict');
    expect((await preview()).exitCode, isNot(0));
    expect(File('${fixture.path}/notes').readAsStringSync(), notes);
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

  test(
      'native packaging rejects any OAuth pair other than the pinned public pair',
      () async {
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
    expect(github, isNot(contains("needs.setup.outputs.app_version !=")));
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
