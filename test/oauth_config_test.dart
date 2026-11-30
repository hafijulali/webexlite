import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';

void main() {
  final config = jsonDecode(File('assets/config.json').readAsStringSync())
      as Map<String, dynamic>;

  test('development web OAuth returns to the local WebexLite server', () {
    expect(config['development']['redirect_uri'], 'http://127.0.0.1:30303/');
  });

  test('local development callback does not replace the production callback', () {
    expect(config['production']['redirect_uri'],
        'https://hafijulali.gitlab.io/webexlite');
  });
}
