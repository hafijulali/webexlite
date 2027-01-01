import 'package:webexlite/core/theme/material_compat.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:webexlite/custom/widgets/message_context_menu.dart';
import 'package:webexlite/custom/widgets/room_context_menu.dart';

void main() {
  testWidgets('dismissing menu invokes no action and retains its page',
      (tester) async {
    var actions = 0;
    await tester.pumpWidget(MaterialApp(
        home: Scaffold(
            body: Builder(
                builder: (context) => TextButton(
                    onPressed: () => MessageContextMenu.show(context,
                        details: TapDownDetails(
                            globalPosition: const Offset(250, 200)),
                        onCopy: () => actions++,
                        onEdit: () => actions++,
                        onDelete: () => actions++),
                    child: const Text('Open menu'))))));
    await tester.tap(find.text('Open menu'));
    await tester.pumpAndSettle();
    expect(find.text('Copy'), findsOneWidget);
    await tester.tapAt(const Offset(20, 20));
    await tester.pumpAndSettle();
    expect(find.text('Copy'), findsNothing);
    expect(find.text('Open menu'), findsOneWidget);
    expect(actions, 0);
    expect(tester.takeException(), isNull);
  });

  testWidgets('nested Navigator menu retains the global pointer location',
      (tester) async {
    await tester.pumpWidget(MaterialApp(
        home: Padding(
            padding: const EdgeInsets.fromLTRB(80, 60, 120, 90),
            child: Navigator(
                onGenerateRoute: (_) => MaterialPageRoute<void>(
                    builder: (_) => Scaffold(
                        body: Padding(
                            padding: const EdgeInsets.only(left: 70, top: 50),
                            child: Builder(
                                builder: (context) => TextButton(
                                    onPressed: () => MessageContextMenu.show(
                                        context,
                                        details: TapDownDetails(
                                            globalPosition:
                                                const Offset(350, 300)),
                                        onEdit: () {},
                                        onDelete: () {},
                                        onCopy: () {}),
                                    child: const Text('Nested open'))))))))));
    await tester.tap(find.text('Nested open'));
    await tester.pumpAndSettle();
    final menu = find
        .ancestor(of: find.text('Edit'), matching: find.byType(Material))
        .first;
    expect(tester.getTopLeft(menu), const Offset(350, 300));
    await tester.tap(find.text('Copy'));
    await tester.pumpAndSettle();
  });

  testWidgets('RTL and scaled text do not flip the pointer anchor',
      (tester) async {
    await tester.pumpWidget(MaterialApp(
        home: Directionality(
            textDirection: TextDirection.rtl,
            child: MediaQuery(
                data: const MediaQueryData(textScaler: TextScaler.linear(2)),
                child: Scaffold(
                    body: Padding(
                        padding: const EdgeInsets.only(left: 80, top: 60),
                        child: Builder(
                            builder: (context) => TextButton(
                                onPressed: () => MessageContextMenu.show(
                                    context,
                                    details: TapDownDetails(
                                        globalPosition: const Offset(150, 120)),
                                    onEdit: () {},
                                    onDelete: () {},
                                    onCopy: () {}),
                                child: const Text('RTL open')))))))));
    await tester.tap(find.text('RTL open'));
    await tester.pumpAndSettle();
    final menu = find
        .ancestor(of: find.text('Edit'), matching: find.byType(Material))
        .first;
    expect(tester.getTopLeft(menu), const Offset(150, 120));
    expect(Directionality.of(tester.element(find.text('Edit'))),
        TextDirection.rtl);
    expect(MediaQuery.textScalerOf(tester.element(find.text('Edit'))).scale(14),
        28);
    expect(tester.takeException(), isNull);
    await tester.tap(find.text('Copy'));
    await tester.pumpAndSettle();
  });

  testWidgets(
      'message helper uses global pointer coordinates from offset caller',
      (tester) async {
    await tester.pumpWidget(MaterialApp(
        home: Scaffold(
            body: Padding(
                padding: const EdgeInsets.only(left: 120, top: 90),
                child: Builder(
                    builder: (context) => TextButton(
                        onPressed: () => MessageContextMenu.show(context,
                            details: TapDownDetails(
                                globalPosition: const Offset(260, 220)),
                            onEdit: () {},
                            onDelete: () {},
                            onCopy: () {}),
                        child: const Text('Open offset menu')))))));
    await tester.tap(find.text('Open offset menu'));
    await tester.pumpAndSettle();
    final menu = find
        .ancestor(of: find.text('Edit'), matching: find.byType(Material))
        .first;
    expect(tester.getTopLeft(menu), const Offset(260, 220));
    await tester.tap(find.text('Copy'));
    await tester.pumpAndSettle();
  });

  testWidgets('room menu stays usable in a viewport shorter than its items',
      (tester) async {
    tester.view.physicalSize = const Size(180, 160);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);
    var left = false;
    await tester.pumpWidget(MaterialApp(
        home: Scaffold(
            body: Builder(
                builder: (context) => TextButton(
                    onPressed: () => RoomContextMenu.show(context,
                        details: TapDownDetails(
                            globalPosition: const Offset(175, 155)),
                        onLeave: () => left = true,
                        onBlock: () {},
                        onArchive: () {},
                        onPin: () {},
                        onMute: () {}),
                    child: const Text('Open'))))));
    await tester.tap(find.text('Open'));
    await tester.pumpAndSettle();
    expect(tester.takeException(), isNull);
    final menu = find
        .ancestor(of: find.text('Archive'), matching: find.byType(Material))
        .first;
    final rect = tester.getRect(menu);
    expect(rect.left, greaterThanOrEqualTo(8));
    expect(rect.top, greaterThanOrEqualTo(8));
    expect(rect.right, lessThanOrEqualTo(172));
    expect(rect.bottom, lessThanOrEqualTo(152));
    await tester.drag(
        find.byType(SingleChildScrollView), const Offset(0, -300));
    await tester.pumpAndSettle();
    await tester.tap(find.text('Leave'));
    await tester.pumpAndSettle();
    expect(left, isTrue);
  });

  testWidgets('message helper retains tap-position API and invokes Copy',
      (tester) async {
    var copied = false;
    await tester.pumpWidget(MaterialApp(
        home: Scaffold(
            body: Builder(
      builder: (context) => TextButton(
          onPressed: () => MessageContextMenu.show(
                context,
                details: TapDownDetails(globalPosition: const Offset(40, 40)),
                onEdit: () {},
                onDelete: () {},
                onCopy: () => copied = true,
              ),
          child: const Text('Open')),
    ))));
    await tester.tap(find.text('Open'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('Copy'));
    await tester.pumpAndSettle();
    expect(copied, isTrue);
    expect(tester.takeException(), isNull);
  });

  testWidgets('room helper retains tap-position API and invokes Block',
      (tester) async {
    var blocked = false;
    await tester.pumpWidget(MaterialApp(
        home: Scaffold(
            body: Builder(
      builder: (context) => TextButton(
          onPressed: () => RoomContextMenu.show(
                context,
                details: TapDownDetails(globalPosition: const Offset(40, 40)),
                onLeave: () {},
                onArchive: () {},
                onBlock: () => blocked = true,
              ),
          child: const Text('Open')),
    ))));
    await tester.tap(find.text('Open'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('Block'));
    await tester.pumpAndSettle();
    expect(blocked, isTrue);
    expect(tester.takeException(), isNull);
  });
}
