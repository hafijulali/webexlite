import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:logger/logger.dart' as lg;
import 'package:packer/logging/file_logger.dart';
import 'package:packer/widgets/log_view.dart';

// Control the asynchronous platform boundary, but exercise the package widget
// consumed by the application, rather than an application-only replacement.
class _LogFile implements File {
  _LogFile({this.lines = const [], this.present = true});

  final List<String> lines;
  final bool present;
  Completer<List<String>>? pendingRead;

  @override
  Future<bool> exists() async => present;

  @override
  Future<List<String>> readAsLines({Encoding encoding = utf8}) async =>
      pendingRead == null ? List.of(lines) : await pendingRead!.future;

  @override
  Future<int> length() async => utf8.encode(lines.join('\n')).length;

  @override
  Stream<FileSystemEvent> watch({
    int events = FileSystemEvent.all,
    bool recursive = false,
  }) =>
      const Stream.empty();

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
          widget is SelectableText &&
          (widget.data ?? widget.textSpan?.toPlainText()) == text,
    );

void main() {
  testWidgets('waits for logger readiness before reading native history', (
    tester,
  ) async {
    final logger = _ViewerLogger(
      _LogFile(lines: ['[2026-11-29 10:00:00.000] [INFO] existing entry']),
      initiallyReady: false,
    );
    addTearDown(logger.entries.close);

    await tester
        .pumpWidget(MaterialApp(home: PackerLogView(fileLogger: logger)));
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
        .pumpWidget(MaterialApp(home: PackerLogView(fileLogger: logger)));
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
        .pumpWidget(MaterialApp(home: PackerLogView(fileLogger: logger)));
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
        .pumpWidget(MaterialApp(home: PackerLogView(fileLogger: logger)));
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
        .pumpWidget(MaterialApp(home: PackerLogView(fileLogger: logger)));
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
        .pumpWidget(MaterialApp(home: PackerLogView(fileLogger: logger)));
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
        .pumpWidget(MaterialApp(home: PackerLogView(fileLogger: logger)));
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
