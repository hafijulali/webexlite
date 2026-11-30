import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:hive_ce/hive.dart';
import 'package:intl/intl.dart';
import 'package:provider/provider.dart';
import 'package:webexapis/webexapis.dart';
import 'package:webexlite/init.dart' as app;
import 'package:webexlite/screens/profile_page/profile_page.dart';

class _ProfileApi extends Fake implements WebexApis {
  final response = Completer<Map<String, dynamic>>();
  @override
  Future<Map<String, dynamic>> getMe() => response.future;
}

class _ProfileBox extends Fake implements Box<dynamic> {
  final entries = <dynamic, dynamic>{};
  @override
  bool get isOpen => true;
  @override
  dynamic get(dynamic key, {dynamic defaultValue}) =>
      entries[key] ?? defaultValue;
  @override
  Future<void> put(dynamic key, dynamic value) async => entries[key] = value;
}

Widget _page(_ProfileApi api) => Provider<WebexApis>.value(
    value: api, child: const MaterialApp(home: ProfilePage()));

const _alice = <String, dynamic>{
  'id': 'person-a',
  'displayName': 'Alice',
  'emails': ['alice@example.invalid', 'alias@example.invalid'],
};

void main() {
  tearDown(() {
    app.currentUserDatabase = null;
    app.currentUserEmail = null;
    app.activeWebexApi.value = null;
  });

  testWidgets(
      'held profile response cannot write into a newly selected account',
      (tester) async {
    final api = _ProfileApi();
    final oldBox = _ProfileBox();
    final newBox = _ProfileBox();
    app.currentUserDatabase = oldBox;
    app.activeWebexApi.value = api;
    await tester.pumpWidget(_page(api));

    app.currentAccountGeneration++;
    app.currentUserDatabase = newBox;
    app.currentUserEmail = 'bob@example.invalid';
    app.activeWebexApi.value = _ProfileApi();
    api.response.complete(_alice);
    await tester.pump();
    expect(oldBox.entries, isEmpty);
    expect(newBox.entries, isEmpty);
    expect(app.currentUserEmail, 'bob@example.invalid');
    expect(find.text('Alice'), findsNothing);
    expect(tester.takeException(), isNull);
    await tester.pumpWidget(const SizedBox());
  });

  testWidgets('a disposed profile ignores late completion and cache writes',
      (tester) async {
    final api = _ProfileApi();
    final box = _ProfileBox();
    app.currentUserDatabase = box;
    await tester.pumpWidget(_page(api));
    await tester.pumpWidget(const SizedBox());
    api.response.complete(_alice);
    await tester.pump();
    expect(tester.takeException(), isNull);
    expect(box.entries, isEmpty);
  });

  testWidgets('current profile uses Webex emails list for identity and display',
      (tester) async {
    final api = _ProfileApi();
    final box = _ProfileBox();
    app.currentUserDatabase = box;
    await tester.pumpWidget(_page(api));
    api.response.complete(_alice);
    await tester.pumpAndSettle();
    expect(app.currentUserEmail, 'alice@example.invalid');
    expect(box.entries['me'], _alice);
    expect(find.text('alice@example.invalid'), findsOneWidget);
    expect(tester.takeException(), isNull);
  });

  testWidgets('profile timestamps are readable in the device local timezone',
      (tester) async {
    const created = '2018-11-13T23:48:31.499Z';
    const lastActivity = '2026-11-30T02:07:44.934Z';
    final api = _ProfileApi();
    final box = _ProfileBox();
    app.currentUserDatabase = box;
    await tester.pumpWidget(_page(api));
    api.response.complete({
      ..._alice,
      'created': created,
      'lastActivity': lastActivity,
    });
    await tester.pumpAndSettle();

    final readable = DateFormat('MMM d, yyyy h:mm a');
    expect(find.text('Created'), findsOneWidget);
    expect(find.text('Last Activity'), findsOneWidget);
    expect(find.text(readable.format(DateTime.parse(created).toLocal())),
        findsOneWidget);
    expect(find.text(readable.format(DateTime.parse(lastActivity).toLocal())),
        findsOneWidget);
    expect(find.text(created), findsNothing);
    expect(find.text(lastActivity), findsNothing);
    expect((box.entries['me'] as Map)['created'], created);
    expect((box.entries['me'] as Map)['lastActivity'], lastActivity);
    expect(tester.takeException(), isNull);
  });

  testWidgets('unavailable profile timestamps have a safe readable fallback',
      (tester) async {
    final api = _ProfileApi();
    app.currentUserDatabase = _ProfileBox();
    await tester.pumpWidget(_page(api));
    api.response.complete({
      ..._alice,
      'created': 'not-a-date',
      'lastActivity': '',
    });
    await tester.pumpAndSettle();

    expect(find.text('N/A'), findsNWidgets(2));
    expect(find.text('not-a-date'), findsNothing);
    expect(tester.takeException(), isNull);
  });
}
