@TestOn('vm')
library;

import 'dart:io';

import 'package:flutter_test/flutter_test.dart';

void main() {
  test('Runner disables module interfaces while preserving its bridging header',
      () {
    final project =
        File('ios/Runner.xcodeproj/project.pbxproj').readAsStringSync();
    final configurations = RegExp(
      r'/\* (Debug|Profile|Release) \*/ = \{\s+isa = XCBuildConfiguration;[\s\S]*?buildSettings = \{([\s\S]*?)\n[ \t]*\};',
    ).allMatches(project).where((match) => match.group(2)!.contains(
        'SWIFT_OBJC_BRIDGING_HEADER = "Runner/Runner-Bridging-Header.h";'));

    expect(configurations.map((match) => match.group(1)),
        unorderedEquals(['Debug', 'Profile', 'Release']));
    for (final configuration in configurations) {
      expect(configuration.group(2),
          contains('BUILD_LIBRARY_FOR_DISTRIBUTION = NO;'),
          reason:
              'Runner ${configuration.group(1)} must override the IosAwnCore '
              'distribution setting: Swift module interfaces cannot use a '
              'bridging header.');
    }
  });
}
