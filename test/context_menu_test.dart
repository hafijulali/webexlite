import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:webexlite/custom/widgets/message_context_menu.dart';
import 'package:webexlite/custom/widgets/room_context_menu.dart';

void main() {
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
