import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:ui' show PointerDeviceKind;

import 'package:webexlite/core/theme/material_compat.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:logger/logger.dart' as lg;
import 'package:packer/logging/file_logger.dart';
import 'package:webexlite/screens/settings_page/log_viewer_page.dart';

// Control the asynchronous platform boundary, but exercise the package widget
// consumed by the application, rather than an application-only replacement.
class _LogFile implements File {
  _LogFile({this.lines = const [], this.present = true});

  final List<String> lines;
  final bool present;
  int readCount = 0;
  Completer<List<String>>? pendingRead;

  @override
  Future<bool> exists() async => present;

  @override
  Future<List<String>> readAsLines({Encoding encoding = utf8}) async {
    readCount++;
    return pendingRead == null ? List.of(lines) : await pendingRead!.future;
  }

  @override
  Future<int> length() async => utf8.encode(lines.join('\n')).length;

  @override
  Stream<FileSystemEvent> watch({
    int events = FileSystemEvent.all,
    bool recursive = false,
  }) => const Stream.empty();

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

class _ViewerLogger implements FileLogger {
  _ViewerLogger(this.file, {bool initiallyReady = true}) {
    if (initiallyReady) initialization.complete();
  }

  final _LogFile file;
  final initialization = Completer<void>();
  final entries = StreamController<String>.broadcast();

  @override
  Future<void> get ready => initialization.future;

  @override
  File get logFile {
    if (!initialization.isCompleted) throw StateError('Not ready');
    return file;
  }

  @override
  Stream<String> get onNewLogEntry => entries.stream;

  @override
  List<String> get memoryLogs => file.lines;

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

Finder _line(String text) => find.byWidgetPredicate(
  (widget) =>
      widget is Text && (widget.data ?? widget.textSpan?.toPlainText()) == text,
);

Future<TestGesture> _drag(WidgetTester tester, Offset a, Offset b) async {
  final gesture = await tester.startGesture(a, kind: PointerDeviceKind.mouse);
  await tester.pumpAndSettle();
  await gesture.moveTo(a + const Offset(24, 0));
  await tester.pump();
  await gesture.moveTo(b);
  await tester.pump();
  return gesture;
}

Future<void> _copy(WidgetTester tester, LogicalKeyboardKey modifier) async {
  await tester.sendKeyDownEvent(modifier);
  await tester.sendKeyEvent(LogicalKeyboardKey.keyC);
  await tester.sendKeyUpEvent(modifier);
  await tester.pump();
}

void main() {
  for (final platform in [TargetPlatform.macOS, TargetPlatform.windows]) {
    testWidgets('copies partial endpoints with original line breaks', (
      tester,
    ) async {
      final lines = ['aa start', '', 'middle', 'end zz', 'untouched'];
      final logger = _ViewerLogger(_LogFile(lines: lines));
      addTearDown(logger.entries.close);
      final messenger = tester.binding.defaultBinaryMessenger;
      String? copied;
      messenger.setMockMethodCallHandler(SystemChannels.platform, (call) async {
        if (call.method == 'Clipboard.setData') {
          copied = (call.arguments as Map)['text'] as String;
        }
        return null;
      });
      addTearDown(
        () => messenger.setMockMethodCallHandler(SystemChannels.platform, null),
      );
      await tester.pumpWidget(
        MaterialApp(home: LogViewerPage(fileLogger: logger)),
      );
      await tester.pumpAndSettle();
      final first = tester.getTopLeft(_line('aa start'));
      final last = tester.getTopLeft(_line('end zz'));
      // Ahem advances one font-size unit per character in widget tests.
      final drag = await _drag(
        tester,
        first + const Offset(36, 8),
        last + const Offset(36, 8),
      );
      await drag.up();
      await tester.pump();
      await _copy(
        tester,
        platform == TargetPlatform.macOS
            ? LogicalKeyboardKey.metaLeft
            : LogicalKeyboardKey.controlLeft,
      );
      expect(copied, 'start\n\nmiddle\nend');
    }, variant: TargetPlatformVariant({platform}));
  }

  testWidgets(
    'edge scroll keeps a large history virtualized and defers prepending during selection',
    (tester) async {
      final lines = List.generate(
        2000,
        (i) => 'row ${i.toString().padLeft(4, '0')} diagnostic payload',
      );
      final file = _LogFile(lines: lines);
      final logger = _ViewerLogger(file);
      addTearDown(logger.entries.close);
      final messenger = tester.binding.defaultBinaryMessenger;
      String? copied;
      messenger.setMockMethodCallHandler(SystemChannels.platform, (call) async {
        if (call.method == 'Clipboard.setData') {
          copied = (call.arguments as Map)['text'] as String;
        }
        return null;
      });
      addTearDown(
        () => messenger.setMockMethodCallHandler(SystemChannels.platform, null),
      );
      await tester.pumpWidget(
        MaterialApp(home: LogViewerPage(fileLogger: logger)),
      );
      await tester.pumpAndSettle();
      final list = tester.widget<ListView>(find.bySubtype<ListView>());
      final controller = list.controller!;
      expect(list.childrenDelegate.estimatedChildCount, 100);
      expect(_line(lines.first), findsNothing);
      controller.jumpTo(controller.position.maxScrollExtent * 0.55);
      await tester.pumpAndSettle();
      final start = tester.getTopLeft(
        find
            .byWidgetPredicate(
              (widget) =>
                  widget is Text && widget.data?.startsWith('row 19') == true,
            )
            .hitTestable()
            .at(15),
      );
      final drag = await _drag(
        tester,
        start + const Offset(2, 8),
        const Offset(80, 0),
      );
      for (var i = 0; i < 70; i++) {
        await tester.pump(const Duration(milliseconds: 25));
      }
      expect(controller.offset, 0);
      expect(file.readCount, 1);
      await drag.up();
      await tester.pumpAndSettle();
      logger.entries.add('live entry after selection');
      await tester.pump();
      await tester.pumpAndSettle(const Duration(milliseconds: 150));
      expect(controller.offset, 0);
      expect(file.readCount, 1);
      await _copy(tester, LogicalKeyboardKey.metaLeft);
      expect(
        copied,
        contains('row 1901 diagnostic payload\nrow 1902 diagnostic payload'),
      );
      expect(copied, isNot(contains('live entry')));
      await tester.tapAt(const Offset(60, 100), kind: PointerDeviceKind.mouse);
      await tester.pumpAndSettle();
      expect(file.readCount, greaterThan(1));
      expect(
        tester
            .widget<ListView>(find.bySubtype<ListView>())
            .childrenDelegate
            .estimatedChildCount,
        greaterThan(101),
      );
      await tester.tap(find.byIcon(Icons.arrow_downward));
      await tester.pumpAndSettle();
      expect(_line('live entry after selection'), findsOneWidget);
    },
    variant: const TargetPlatformVariant({TargetPlatform.macOS}),
  );

  testWidgets('waits for logger readiness before reading native history', (
    tester,
  ) async {
    final logger = _ViewerLogger(
      _LogFile(lines: ['[2026-11-29 10:00:00.000] [INFO] existing entry']),
      initiallyReady: false,
    );
    addTearDown(logger.entries.close);

    await tester
        .pumpWidget(MaterialApp(home: LogViewerPage(fileLogger: logger)));
    expect(tester.takeException(), isNull);

    logger.initialization.complete();
    await tester.pumpAndSettle();
    expect(_line(logger.file.lines.single), findsOneWidget);
  });

  testWidgets('native view receives live entries even without an initial file',
      (
    tester,
  ) async {
    final logger = _ViewerLogger(_LogFile(present: false));
    addTearDown(logger.entries.close);
    await tester
        .pumpWidget(MaterialApp(home: LogViewerPage(fileLogger: logger)));
    await tester.pumpAndSettle();

    const entry = '[2026-11-29 10:00:00.000] [INFO] live entry';
    logger.entries.add('$entry\ncontinuation\n');
    await tester.pump();
    await tester.pumpAndSettle(const Duration(milliseconds: 150));

    expect(_line(entry), findsOneWidget);
    expect(_line('continuation'), findsOneWidget);
    expect(_line(''), findsNothing);
    expect(tester.takeException(), isNull);
  });

  testWidgets(
      'live formatted entries honor severity and case-insensitive search', (
    tester,
  ) async {
    final logger = _ViewerLogger(_LogFile());
    addTearDown(logger.entries.close);
    await tester
        .pumpWidget(MaterialApp(home: LogViewerPage(fileLogger: logger)));
    await tester.pumpAndSettle();
    const warning = '[2026-11-29 10:00:00.000] [WARNING] Network retry';
    const info = '[2026-11-29 10:00:00.001] [INFO] Network ready';
    logger.entries.add(warning);
    logger.entries.add(info);
    await tester.pump();
    await tester.pumpAndSettle(const Duration(milliseconds: 150));

    await tester.tap(find.byType(DropdownButton<lg.Level>));
    await tester.pumpAndSettle();
    await tester.tap(find.text('warning').last);
    await tester.pumpAndSettle();
    expect(_line(warning), findsOneWidget);
    expect(_line(info), findsNothing);

    await tester.enterText(find.byType(TextField), 'NETWORK');
    await tester.pumpAndSettle(const Duration(milliseconds: 350));
    expect(_line(warning), findsOneWidget);
    await tester.enterText(find.byType(TextField), 'not present');
    await tester.pumpAndSettle(const Duration(milliseconds: 350));
    expect(_line(warning), findsNothing);
  });

  testWidgets('disposal cancels live subscription and pending debounce work', (
    tester,
  ) async {
    final logger = _ViewerLogger(_LogFile());
    addTearDown(logger.entries.close);
    await tester
        .pumpWidget(MaterialApp(home: LogViewerPage(fileLogger: logger)));
    await tester.pumpAndSettle();
    expect(logger.entries.hasListener, isTrue);
    logger.entries.add('[2026-11-29 10:00:00.000] [INFO] queued');
    await tester.pump();
    await tester.enterText(find.byType(TextField), 'queued');
    await tester.pumpWidget(const MaterialApp(home: SizedBox.shrink()));
    await tester.pump(const Duration(milliseconds: 500));

    expect(logger.entries.hasListener, isFalse);
    logger.entries.add('after dispose');
    await tester.pump(const Duration(milliseconds: 500));
    expect(tester.takeException(), isNull);
  });

  testWidgets('ignores native history completion after disposal',
      (tester) async {
    final file = _LogFile()..pendingRead = Completer<List<String>>();
    final logger = _ViewerLogger(file);
    addTearDown(logger.entries.close);
    await tester
        .pumpWidget(MaterialApp(home: LogViewerPage(fileLogger: logger)));
    await tester.pump();
    await tester.pumpWidget(const MaterialApp(home: SizedBox.shrink()));
    file.pendingRead!.complete(['[2026-11-29 10:00:00.000] [INFO] too late']);
    await tester.pumpAndSettle();

    expect(tester.takeException(), isNull);
  });

  testWidgets('does not duplicate live entries included in initial history', (
    tester,
  ) async {
    final file = _LogFile()..pendingRead = Completer<List<String>>();
    final logger = _ViewerLogger(file);
    addTearDown(logger.entries.close);
    await tester
        .pumpWidget(MaterialApp(home: LogViewerPage(fileLogger: logger)));
    await tester.pump();
    const entry = '[2026-11-29 10:00:00.000] [INFO] during history load';
    logger.entries.add(entry);
    await tester.pump();
    file.pendingRead!.complete([entry]);
    await tester.pumpAndSettle(const Duration(milliseconds: 150));

    expect(_line(entry), findsOneWidget);
  });

  testWidgets('continuous logging flushes without waiting for a quiet period', (
    tester,
  ) async {
    final logger = _ViewerLogger(_LogFile());
    addTearDown(logger.entries.close);
    await tester
        .pumpWidget(MaterialApp(home: LogViewerPage(fileLogger: logger)));
    await tester.pumpAndSettle();
    const first = '[2026-11-29 10:00:00.000] [INFO] first';
    logger.entries.add(first);
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 60));
    logger.entries.add('[2026-11-29 10:00:00.060] [INFO] second');
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 60));

    expect(_line(first), findsOneWidget);
    await tester.pumpWidget(const MaterialApp(home: SizedBox.shrink()));
    await tester.pumpAndSettle();
  });
}
