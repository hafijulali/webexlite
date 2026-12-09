@TestOn('vm && !windows')
library;

import 'dart:io';

import 'package:flutter_test/flutter_test.dart';

// Exercise the real recipes, replacing only the SDK/toolchain boundary.
// This POSIX harness runs on macOS/Linux. The Windows release recipe requires
// native Windows Flutter plus Git Bash/Make and is not physically verified here.
void main() {
  test('release lockfile contains no local path dependencies', () {
    final lockfile = File('pubspec.lock').readAsStringSync();
    expect(RegExp(r'^\s+source: path$', multiLine: true).hasMatch(lockfile),
        isFalse);
  });

  test('CI packages unsigned iOS apps and publishes trusted versioned releases',
      () {
    final workflow = File('.github/workflows/ci.yaml').readAsStringSync();
    expect(workflow, contains('make build-ios'));
    expect(workflow, contains(r'${APP_NAME}-${APP_VERSION}-ios-arm64.zip'));
    expect(workflow, isNot(contains('flutter build ipa')));
    expect(workflow, isNot(contains(r'gh release upload ${{ github.ref }}')));
    expect(
        workflow, contains("needs.setup.outputs.release_requested == 'true'"));
    expect(workflow, contains("github.event_name == 'workflow_dispatch'"));
    expect(workflow, contains(r'tag="v$APP_VERSION"'));
    expect(
        workflow, contains(r'gh release create "$tag" --target "$GITHUB_SHA"'));
    expect(workflow, contains('permissions:\n      contents: write'));
    expect(workflow, contains(r'gh release upload "$tag" dist/* --clobber'));
    expect(workflow, isNot(contains('secrets.GH_PAT')));
  });

  late Directory workspace;
  late File log;
  late String flutter;

  setUp(() async {
    workspace = await Directory.systemTemp.createTemp('release build fixture ');
    await File('Makefile').copy('${workspace.path}/Makefile');
    await File('${workspace.path}/pubspec.yaml').writeAsString(
      'name: release_fixture\nversion: 1.2.3+4\n',
    );
    await File('${workspace.path}/.env').writeAsString(
      'CLIENT_ID=synthetic-public-client\n'
      'CLIENT_SECRET=synthetic-private-secret\n'
      'PRIVATE_EXTRA=synthetic-private-setting\n',
    );
    final bin = await Directory('${workspace.path}/fake sdk').create();
    flutter = '${bin.path}/flutter';
    log = File('${workspace.path}/calls');
    await File(flutter).writeAsString(r'''#!/bin/sh
set -eu
printf 'CALL\n' >> "$FAKE_LOG"
printf '%s\n' "$@" >> "$FAKE_LOG"
symbols=''
output=''
for arg in "$@"; do
  case "$arg" in
    --split-debug-info=*) symbols=${arg#*=} ;;
    --output=*) output=${arg#*=} ;;
  esac
done
if [ -n "$symbols" ]; then
  mkdir -p "$symbols"
  printf '%s' "$FAKE_BUILD_ID" > "$symbols/app.symbols"
fi
if [ "${FAKE_FAIL:-0}" = 1 ]; then
  echo 'synthetic Flutter failure' >&2
  exit 23
fi
if [ "${1:-}" = build ]; then
  case "${2:-}" in
    apk|appbundle)
      if [ "${FAKE_SKIP_MAPPING:-0}" != 1 ]; then
        mkdir -p build/app/outputs/mapping/release
        printf '%s' "$FAKE_BUILD_ID" > build/app/outputs/mapping/release/mapping.txt
      fi ;;
  esac
fi
if [ -n "$output" ]; then
  mkdir -p "$output"
  printf '%s' "$FAKE_BUILD_ID" > "$output/index.html"
  if [ "${FAKE_SKIP_WEB_ENV:-0}" != 1 ]; then
    mkdir -p "$output/assets"
    cp .env "$output/assets/.env"
  fi
fi
''');
    expect((await Process.run('chmod', ['+x', flutter])).exitCode, 0);
  });

  tearDown(() => workspace.delete(recursive: true));

  Future<ProcessResult> build(
    List<String> arguments, {
    String id = 'matching-build',
    bool fail = false,
    bool skipMapping = false,
    bool skipWebEnv = false,
  }) =>
      Process.run(
        'make',
        ['--no-print-directory', ...arguments, 'FLUTTER=$flutter'],
        workingDirectory: workspace.path,
        environment: {
          // Protect even the old, hard-coded Flutter recipes from using a real SDK.
          'PATH':
              '${File(flutter).parent.path}:${Platform.environment['PATH']}',
          'FAKE_LOG': log.path,
          'FAKE_BUILD_ID': id,
          'FAKE_FAIL': fail ? '1' : '0',
          'FAKE_SKIP_MAPPING': skipMapping ? '1' : '0',
          'FAKE_SKIP_WEB_ENV': skipWebEnv ? '1' : '0',
        },
      );

  const sourceA = 'aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa';
  const sourceB = 'bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb';
  const sourceC = 'cccccccccccccccccccccccccccccccccccccccc';

  String marker(String platform) =>
      'release_fixture-1.2.3-$platform-source.sha';
  String package(String platform) => 'release_fixture-1.2.3-$platform-any.zip';
  var publishAttempt = 0;

  Future<Directory> releaseFixture() async {
    final release = await Directory('${workspace.path}/release').create();
    final gh = File('${File(flutter).parent.path}/gh');
    await gh.writeAsString(r'''#!/bin/bash
set -euo pipefail
printf '%s\n' "$*" >> "$FAKE_GH_LOG"
case "$1 $2" in
  'release view')
    if [[ " $* " == *' --json assets '* ]]; then
      for asset in "$FAKE_RELEASE_DIR"/*; do
        [[ ! -f "$asset" ]] || printf '%s\n' "${asset##*/}"
      done
    fi
    exit 0 ;;
  'api '*)
    route=$2
    if [[ "$route" == */compare/v1.2.3...* ]]; then
      printf '%s\n' ahead
    else
      [[ "${FAKE_COMPARE_FAIL:-0}" != 1 ]] || exit 41
      comparison=${route##*/compare/}
      before=${comparison%%...*}
      after=${comparison#*...}
      if [[ "$before" == "$after" ]]; then
        printf '%s\n' identical
      elif [[ "$before" == aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa &&
              ( "$after" == bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb || "$after" == cccccccccccccccccccccccccccccccccccccccc ) ||
              "$before" == bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb && "$after" == cccccccccccccccccccccccccccccccccccccccc ]]; then
        printf '%s\n' ahead
      elif [[ "$before" == bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb && "$after" == aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa ||
              "$before" == cccccccccccccccccccccccccccccccccccccccc && ( "$after" == aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa || "$after" == bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb ) ]]; then
        printf '%s\n' behind
      else
        printf '%s\n' diverged
      fi
    fi
    exit 0 ;;
  'release download')
    [[ "${FAKE_DOWNLOAD_FAIL:-0}" != 1 ]] || exit 42
    shift 3
    while [[ $# -gt 0 ]]; do
      case "$1" in
        --pattern) pattern=$2; shift 2 ;;
        --output) output=$2; shift 2 ;;
        *) exit 90 ;;
      esac
    done
    cp "$FAKE_RELEASE_DIR/$pattern" "$output"
    exit 0 ;;
  'release upload')
    shift 3
    for input in "$@"; do
      [[ "$input" != --clobber ]] || continue
      asset=${input##*/}
      if [[ "$asset" == *-source.sha ]]; then
        # Real gh --clobber deletes the previous asset before uploading.
        rm -f "$FAKE_RELEASE_DIR/$asset"
        [[ "${FAKE_MARKER_FAIL:-0}" != 1 ]] || exit 43
      else
        [[ "${FAKE_PACKAGE_FAIL:-0}" != 1 ]] || exit 44
      fi
      cp "$input" "$FAKE_RELEASE_DIR/$asset"
    done
    exit 0 ;;
  *) exit 91 ;;
esac
''');
    expect((await Process.run('chmod', ['+x', gh.path])).exitCode, 0);
    return release;
  }

  Future<ProcessResult> publish(String source,
      {String platform = 'android',
      Map<String, String> failures = const {}}) async {
    final workflow = File('.github/workflows/ci.yaml').readAsStringSync();
    const heading = '      - name: Publish platform packages\n';
    final step = workflow.substring(workflow.indexOf(heading) + heading.length);
    final body = step
        .substring(step.indexOf('        run: |\n') + 15)
        .split('\n      - name:')
        .first;
    final script = body
        .split('\n')
        .map(
            (line) => line.startsWith('          ') ? line.substring(10) : line)
        .join('\n');
    final dist = await Directory('${workspace.path}/dist').create();
    for (final item in dist.listSync()) {
      await item.delete();
    }
    await File('${dist.path}/${package(platform)}').writeAsString(source);
    final runner =
        await Directory('${workspace.path}/runner-${publishAttempt++}')
            .create();
    return Process.run(
        'bash', ['--noprofile', '--norc', '-eo', 'pipefail', '-c', script],
        workingDirectory: workspace.path,
        environment: {
          'PATH':
              '${File(flutter).parent.path}:${Platform.environment['PATH']}',
          'APP_NAME': 'release_fixture',
          'APP_VERSION': '1.2.3',
          'APP_FULL_VERSION': '1.2.3+4',
          'PLATFORM': platform,
          'GITHUB_SHA': source,
          'GITHUB_REF_TYPE': 'tag',
          'GITHUB_EVENT_NAME': 'push',
          'GH_REPO': 'synthetic/release-fixture',
          'RUNNER_TEMP': runner.path,
          'FAKE_RELEASE_DIR': '${workspace.path}/release',
          'FAKE_GH_LOG': '${workspace.path}/gh-calls',
          ...failures,
        });
  }

  test(
      'platform publication advances monotonically and allows same-source retry',
      () async {
    final release = await releaseFixture();
    for (final source in [sourceA, sourceB, sourceB, sourceC]) {
      final result = await publish(source);
      expect(result.exitCode, 0, reason: '${result.stdout}\n${result.stderr}');
      expect(File('${release.path}/${marker('android')}').existsSync(), isTrue,
          reason: 'Publication must reserve its exact source before packages.');
      expect(
          File('${release.path}/${marker('android')}')
              .readAsStringSync()
              .trim(),
          source);
    }
    final rollback = await publish(sourceA);
    expect(rollback.exitCode, isNot(0));
    expect(File('${release.path}/${package('android')}').readAsStringSync(),
        sourceC);
  });

  test('guarded publisher rejects source older than platform reservation',
      () async {
    final release = await releaseFixture();
    await File('${release.path}/${marker('android')}').writeAsString(sourceB);
    final existing = File('${release.path}/${package('android')}');
    await existing.writeAsString(sourceB);
    expect((await publish(sourceA)).exitCode, isNot(0));
    expect(existing.readAsStringSync(), sourceB);
  });

  test('legacy platform packages without source provenance fail closed',
      () async {
    final release = await releaseFixture();
    final existing = File('${release.path}/${package('android')}');
    await existing.writeAsString('unknown legacy source');
    expect((await publish(sourceB)).exitCode, isNot(0));
    expect(existing.readAsStringSync(), 'unknown legacy source');
  });

  test('publication provenance is independent for each exact platform',
      () async {
    final release = await releaseFixture();
    expect((await publish(sourceB)).exitCode, 0);
    expect((await publish(sourceA, platform: 'web')).exitCode, 0);
    expect(
        File('${release.path}/${marker('android')}').readAsStringSync().trim(),
        sourceB);
    expect(File('${release.path}/${marker('web')}').readAsStringSync().trim(),
        sourceA);
  });

  test('platform package detection requires exact dash boundaries', () async {
    final release = await releaseFixture();
    await File('${release.path}/release_fixture-1.2.3-androidish-any.zip')
        .writeAsString('different platform');
    expect((await publish(sourceA)).exitCode, 0);
  });

  for (final failure in ['malformed', 'diverged', 'compare', 'download']) {
    test('untrustworthy platform provenance fails closed: $failure', () async {
      final release = await releaseFixture();
      await File('${release.path}/${marker('android')}')
          .writeAsString(failure == 'malformed'
              ? 'not a source SHA'
              : failure == 'diverged'
                  ? 'dddddddddddddddddddddddddddddddddddddddd'
                  : sourceC);
      await File('${release.path}/${package('android')}')
          .writeAsString('retained');
      final result = await publish(sourceB, failures: {
        if (failure == 'compare') 'FAKE_COMPARE_FAIL': '1',
        if (failure == 'download') 'FAKE_DOWNLOAD_FAIL': '1',
      });
      expect(result.exitCode, isNot(0));
      expect(File('${release.path}/${package('android')}').readAsStringSync(),
          'retained');
    });
  }

  test('interrupted marker replacement blocks packages and later unknown retry',
      () async {
    final release = await releaseFixture();
    expect((await publish(sourceA)).exitCode, 0);
    final failed = await publish(sourceB, failures: {'FAKE_MARKER_FAIL': '1'});
    expect(failed.exitCode, isNot(0));
    expect(File('${release.path}/${package('android')}').readAsStringSync(),
        sourceA);
    expect(File('${release.path}/${marker('android')}').existsSync(), isFalse);
    expect((await publish(sourceA)).exitCode, isNot(0));
    expect(File('${release.path}/${package('android')}').readAsStringSync(),
        sourceA);
  });

  test('failed package upload fences older guarded publisher sources',
      () async {
    final release = await releaseFixture();
    expect((await publish(sourceA)).exitCode, 0);
    expect(
        (await publish(sourceB, failures: {'FAKE_PACKAGE_FAIL': '1'})).exitCode,
        isNot(0));
    expect(
        File('${release.path}/${marker('android')}').readAsStringSync().trim(),
        sourceB);
    expect((await publish(sourceA)).exitCode, isNot(0));
    expect(File('${release.path}/${package('android')}').readAsStringSync(),
        sourceA);
  });

  List<List<String>> calls() => log
      .readAsStringSync()
      .split('CALL\n')
      .skip(1)
      .map((call) => call.trimRight().split('\n'))
      .toList();

  String flagValue(List<String> args, String flag) {
    final values = args.where((arg) => arg.startsWith('$flag=')).toList();
    expect(values, hasLength(1), reason: 'Expected exactly one $flag=<path>');
    return values.single.substring(flag.length + 1);
  }

  Directory resolve(String path) => Directory('${workspace.path}/$path');

  test('web release allowlists public runtime env and preserves source bytes',
      () async {
    final source = File('${workspace.path}/.env');
    final before = await source.readAsBytes();
    final result = await build(['build-web']);
    expect(result.exitCode, 0, reason: '${result.stdout}\n${result.stderr}');
    final output = flagValue(calls().single, '--output');
    final bundled = File('${resolve(output).path}/assets/.env');
    expect(await bundled.readAsString(),
        'CLIENT_ID=synthetic-public-client\n\nCLIENT_SECRET=\n');
    expect(await source.readAsBytes(), orderedEquals(before));
  });

  test('web release fails closed when expected runtime env asset is missing',
      () async {
    final source = File('${workspace.path}/.env');
    final before = await source.readAsBytes();
    final result = await build(['build-web'], skipWebEnv: true);
    expect(result.exitCode, isNot(0));
    expect(result.stderr, contains('Missing web runtime environment asset'));
    expect(result.stdout, isNot(contains('Release build complete:')));
    expect(await source.readAsBytes(), orderedEquals(before));
  });

  const targets = {
    'apk': 'apk',
    'aab': 'appbundle',
    'ios': 'ios',
    'macos': 'macos',
    'linux': 'linux',
    'windows': 'windows',
    'web': 'web',
  };

  for (final entry in targets.entries) {
    test('${entry.key} is an incremental explicit release build', () async {
      final result = await build(['build-${entry.key}']);
      expect(result.exitCode, 0, reason: '${result.stdout}\n${result.stderr}');
      final invocations = calls();
      expect(invocations, hasLength(1),
          reason: 'No clean or dependency prerequisites');
      final args = invocations.single;
      expect(args.take(2), ['build', entry.value]);
      expect(args, contains('--release'));
      expect(args, isNot(contains('--obfuscate')));
      if (entry.key == 'web') {
        expect(args, contains('--no-source-maps'));
        expect(args, isNot(contains('--wasm')));
        expect(
            args.any((arg) => arg.startsWith('--split-debug-info')), isFalse);
        final output = flagValue(args, '--output');
        expect(output, startsWith('.artifacts/releases/web/'));
        expect(output, endsWith('/bundle'));
        expect(File('${resolve(output).path}/index.html').readAsStringSync(),
            'matching-build');
        expect(Directory('${workspace.path}/build/web').existsSync(), isFalse);
      } else {
        expect(args, isNot(contains('--no-source-maps')));
        final symbols = flagValue(args, '--split-debug-info');
        expect(symbols, startsWith('.artifacts/releases/${entry.key}/'));
        expect(symbols, endsWith('/symbols'));
        expect(File('${resolve(symbols).path}/app.symbols').readAsStringSync(),
            'matching-build');
        if (entry.key == 'apk' || entry.key == 'aab') {
          final map = File('${resolve(symbols).parent.path}/r8-mapping.txt');
          expect(map.readAsStringSync(), 'matching-build');
        }
      }
      if (entry.key == 'apk') expect(args, contains('--split-per-abi'));
      if (entry.key == 'ios') expect(args, contains('--no-codesign'));
    });
  }

  test('generic build dispatches all platforms and Android aliases', () async {
    final aliases = {...targets, 'android': 'apk', 'appbundle': 'appbundle'};
    for (final entry in aliases.entries) {
      final result = await build(['build', 'PLATFORM=${entry.key}']);
      expect(result.exitCode, 0, reason: '${result.stdout}\n${result.stderr}');
      expect(calls().last.take(2), ['build', entry.value]);
      expect(calls().last, contains('--release'));
    }
    expect(calls(), hasLength(aliases.length));
  });

  test('generic build rejects missing or unsupported platform before Flutter',
      () async {
    for (final arguments in [
      ['build'],
      ['build', 'PLATFORM=unsupported'],
    ]) {
      final result = await build(arguments);
      expect(result.exitCode, isNot(0));
      expect(log.existsSync(), isFalse);
    }
  });

  test('unique release directories preserve symbols and matching R8 maps',
      () async {
    for (final id in ['first', 'second']) {
      final result = await build(['build-apk'], id: id);
      expect(result.exitCode, 0, reason: '${result.stdout}\n${result.stderr}');
    }
    final paths =
        calls().map((args) => flagValue(args, '--split-debug-info')).toList();
    expect(paths.toSet(), hasLength(2));
    for (var i = 0; i < paths.length; i++) {
      final symbols = resolve(paths[i]);
      final expected = i == 0 ? 'first' : 'second';
      expect(File('${symbols.path}/app.symbols').readAsStringSync(), expected);
      expect(File('${symbols.parent.path}/r8-mapping.txt').readAsStringSync(),
          expected);
    }
  });

  test('quoted paths and additional build arguments reach Flutter unchanged',
      () async {
    final result = await build([
      'build-web',
      'RELEASE_ROOT=.artifacts/release archives',
      'BUILD_ARGS=--dart-define="LABEL=hello world" --base-href=/preview/ --wasm --build-number=42',
    ]);
    expect(result.exitCode, 0, reason: '${result.stdout}\n${result.stderr}');
    expect(calls(), hasLength(1));
    final args = calls().single;
    expect(
        args,
        containsAll([
          '--dart-define=LABEL=hello world',
          '--base-href=/preview/',
          '--wasm',
          '--build-number=42'
        ]));
    final output = flagValue(args, '--output');
    expect(output, startsWith('.artifacts/release archives/web/'));
    expect(File('${resolve(output).path}/index.html').existsSync(), isTrue);
  });

  test('web builds are isolated from earlier bundles and preview output',
      () async {
    final preview = File('${workspace.path}/build/web/livepreview/index.html');
    await preview.parent.create(recursive: true);
    await preview.writeAsString('running preview');
    for (final id in ['first-web', 'second-web']) {
      final result = await build(['build-web'], id: id);
      expect(result.exitCode, 0, reason: '${result.stdout}\n${result.stderr}');
    }
    final outputs = calls().map((args) => flagValue(args, '--output')).toList();
    expect(outputs.toSet(), hasLength(2));
    expect(File('${resolve(outputs.first).path}/index.html').readAsStringSync(),
        'first-web');
    expect(preview.readAsStringSync(), 'running preview');
  });

  test(
      'failed Flutter build propagates without success or changing old symbols',
      () async {
    expect((await build(['build-apk'], id: 'good')).exitCode, 0);
    final previous = resolve(flagValue(calls().last, '--split-debug-info'));
    final result = await build(['build-apk'], id: 'failed', fail: true);
    expect(result.exitCode, isNot(0));
    expect('${result.stdout}', isNot(contains('Release build complete')));
    expect(File('${previous.path}/app.symbols').readAsStringSync(), 'good');
    expect(File('${previous.parent.path}/r8-mapping.txt').readAsStringSync(),
        'good');
    final failed = resolve(flagValue(calls().last, '--split-debug-info'));
    expect(failed.path, isNot(previous.path));
    expect(File('${failed.parent.path}/r8-mapping.txt').existsSync(), isFalse);
  });

  test('missing mandatory Android mapping fails without a success message',
      () async {
    final result = await build(['build-aab'], skipMapping: true);
    expect(result.exitCode, isNot(0));
    expect('${result.stdout}', isNot(contains('Release build complete')));
  });
}
