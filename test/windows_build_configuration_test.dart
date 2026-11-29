@TestOn('vm')
library;

import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';

void main() {
  test('Windows permissions plugin does not request legacy coroutine mode', () {
    final configFile = File('.dart_tool/package_config.json').absolute;
    final config = jsonDecode(configFile.readAsStringSync()) as Map;
    final packages = config['packages'] as List;
    final plugin = packages.cast<Map>().singleWhere(
        (package) => package['name'] == 'permission_handler_windows');
    final root = configFile.uri.resolve('${plugin['rootUri']}/');
    final cmake =
        File.fromUri(root.resolve('windows/CMakeLists.txt')).readAsStringSync();
    expect(cmake, isNot(contains('/await')),
        reason: 'Legacy /await pulls in experimental/coroutine, rejected by '
            'current Visual Studio. Use the upstream C++20 plugin fix.');
    expect(cmake, contains('cxx_std_20'));
  });

  test('Windows plugins can configure legacy Firebase policies with CMake 4',
      () async {
    ProcessResult version;
    try {
      version = await Process.run('cmake', ['--version']);
    } on ProcessException {
      markTestSkipped('CMake is not installed');
      return;
    }
    final major = RegExp(r'cmake version (\d+)')
        .firstMatch(version.stdout.toString())
        ?.group(1);
    if (major == null || int.parse(major) < 4) {
      markTestSkipped('The legacy policy regression requires CMake 4');
      return;
    }

    final configuration = File('windows/CMakeLists.txt').readAsStringSync();
    const startMarker = '# Generated plugin build rules';
    const endMarker = 'include(flutter/generated_plugins.cmake)';
    final start = configuration.indexOf(startMarker);
    final end = configuration.indexOf(endMarker, start);
    expect(start, greaterThanOrEqualTo(0));
    expect(end, greaterThan(start));
    final pluginConfiguration =
        configuration.substring(start, end + endMarker.length);

    final fixture =
        Directory.systemTemp.createTempSync('webexlite-cmake-policy-');
    addTearDown(() => fixture.deleteSync(recursive: true));
    Directory('${fixture.path}/legacy').createSync();
    Directory('${fixture.path}/flutter').createSync();
    File('${fixture.path}/legacy/CMakeLists.txt').writeAsStringSync(
      'cmake_minimum_required(VERSION 3.1)\nproject(firebase_fixture NONE)\n',
    );
    File('${fixture.path}/flutter/generated_plugins.cmake')
        .writeAsStringSync('add_subdirectory(legacy)\n');
    File('${fixture.path}/CMakeLists.txt').writeAsStringSync(
      'cmake_minimum_required(VERSION 3.14)\n'
      'project(windows_policy_fixture NONE)\n'
      '$pluginConfiguration\n',
    );

    final result = await Process.run(
      'cmake',
      ['-S', '.', '-B', 'build'],
      workingDirectory: fixture.path,
      environment: {'CMAKE_POLICY_VERSION_MINIMUM': ''},
    );
    expect(result.exitCode, 0, reason: '${result.stdout}\n${result.stderr}');
  });
}
