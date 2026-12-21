import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:webexlite/main.dart' as app;
import 'package:webexlite/core/services/startup_failure.dart';

void main() {
  testWidgets('update work starts after usable UI and cannot block it',
      (tester) async {
    final application = Completer<Widget>();
    final updates = Completer<void>();
    var calls = 0;
    var sawApplication = false;
    await tester.pumpWidget(app.AppBootstrap(
      initialize: () => application.future,
      initializeAfterStartup: () {
        calls++;
        sawApplication = find.text('Ready inbox').evaluate().isNotEmpty;
        return updates.future;
      },
    ));
    expect(calls, 0);
    application.complete(const MaterialApp(home: Text('Ready inbox')));
    await tester.pump();
    await tester.pump();
    expect(calls, 1);
    expect(sawApplication, isTrue);
    expect(find.text('Ready inbox'), findsOneWidget);
    updates.completeError(StateError('synthetic updater failure'));
    await tester.pump();
    expect(tester.takeException(), isNull);
    expect(find.text('Ready inbox'), findsOneWidget);
  });

  testWidgets('startup failure never starts automatic updates', (tester) async {
    var calls = 0;
    await tester.pumpWidget(app.AppBootstrap(
      initialize: () async => throw StateError('synthetic startup failure'),
      initializeAfterStartup: () async { calls++; },
    ));
    await tester.pumpAndSettle();
    expect(calls, 0);
  });

  testWidgets('paints startup before initialization and keeps it until ready',
      (tester) async {
    final ready = Completer<Widget>();
    var calls = 0;
    await tester.pumpWidget(app.AppBootstrap(initialize: () {
      calls++;
      expect(find.text('Starting WebexLite…'), findsOneWidget);
      return ready.future;
    }));

    expect(find.text('Starting WebexLite…'), findsOneWidget);
    expect(calls, 1);
    await tester.pump(const Duration(seconds: 1));
    expect(find.text('Starting WebexLite…'), findsOneWidget);
    expect(calls, 1);

    ready.complete(const MaterialApp(home: Text('Inbox ready')));
    await tester.pump();
    expect(find.text('Inbox ready'), findsOneWidget);
  });

  testWidgets('optional initialization cannot hold up the inbox',
      (tester) async {
    final optional = Completer<void>();
    var optionalCalls = 0;
    await tester.pumpWidget(app.AppBootstrap(
      initialize: () async => const MaterialApp(home: Text('Inbox ready')),
      initializeOptional: () {
        optionalCalls++;
        return optional.future;
      },
    ));
    await tester.pump();
    expect(find.text('Inbox ready'), findsOneWidget);
    expect(optionalCalls, 1);
    optional.completeError(StateError('synthetic optional failure'));
    await tester.pump();
    expect(tester.takeException(), isNull);
    expect(find.text('Inbox ready'), findsOneWidget);
  });

  testWidgets('startup failure stays safe without automatic retry',
      (tester) async {
    var calls = 0;
    await tester.pumpWidget(app.AppBootstrap(initialize: () async {
      calls++;
      throw StateError('synthetic startup failure');
    }));
    await tester.pump();
    expect(find.textContaining('could not start safely'), findsOneWidget);
    await tester.pump(const Duration(seconds: 2));
    expect(calls, 1);
    expect(tester.takeException(), isNull);
  });

  testWidgets('an unknown startup error does not claim another instance exists',
      (tester) async {
    await tester.pumpWidget(app.AppBootstrap(initialize: () async {
      throw StateError('synthetic-private-value');
    }));
    await tester.pump();
    expect(find.textContaining('Close other WebexLite windows'), findsNothing);
    expect(find.textContaining('synthetic-private-value'), findsNothing);
    expect(find.text('Details'), findsOneWidget);
    expect(find.text('Exit'), findsOneWidget);
  });

  testWidgets('explicit pre-storage failure can retry without resetting data',
      (tester) async {
    var calls = 0;
    await tester.pumpWidget(app.AppBootstrap(initialize: () async {
      if (++calls == 1) {
        throw StartupFailure.capture(
            StartupPhase.logging, StateError('synthetic'),
            retrySafe: true);
      }
      return const MaterialApp(home: Text('Recovered inbox'));
    }));
    await tester.pumpAndSettle();
    expect(calls, 1);
    await tester.tap(find.text('Retry'));
    await tester.pumpAndSettle();
    expect(calls, 2);
    expect(find.text('Recovered inbox'), findsOneWidget);
  });

  testWidgets('a late logging failure never exposes in-process Retry',
      (tester) async {
    await tester.pumpWidget(app.AppBootstrap(initialize: () async {
      throw StartupFailure.capture(
          StartupPhase.logging, StateError('synthetic-after-storage'));
    }));
    await tester.pumpAndSettle();
    expect(find.text('Retry'), findsNothing);
    expect(
        find.textContaining('initialize application logging'), findsOneWidget);
  });

  testWidgets('late startup completion cannot remount a disposed bootstrap',
      (tester) async {
    final ready = Completer<Widget>();
    await tester.pumpWidget(app.AppBootstrap(initialize: () => ready.future));
    await tester.pumpWidget(const SizedBox());
    ready.complete(const MaterialApp(home: Text('Stale inbox')));
    await tester.pump();
    expect(find.text('Stale inbox'), findsNothing);
    expect(tester.takeException(), isNull);
  });
}
