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
        'CLIENT_ID=synthetic-public-client\nCLIENT_SECRET=\n');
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
