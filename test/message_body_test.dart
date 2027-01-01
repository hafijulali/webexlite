import 'package:flutter/gestures.dart';
import 'package:webexlite/core/theme/material_compat.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:webexlite/screens/messages_page/widgets/message_body.dart';

Iterable<TextSpan> _spans(InlineSpan span) sync* {
  if (span is TextSpan) {
    yield span;
    for (final child in span.children ?? <InlineSpan>[]) {
      yield* _spans(child);
    }
  }
}

List<TextSpan> _renderedSpans(WidgetTester tester) => [
      for (final widget in tester.allWidgets)
        if (widget is RichText) ..._spans(widget.text),
    ];

String _renderedText(WidgetTester tester) => tester
    .widgetList<RichText>(find.byType(RichText))
    .map((widget) => widget.text.toPlainText())
    .join('\n');

Future<void> _pumpBody(
  WidgetTester tester, {
  String? text,
  String? markdown,
  String? html,
  bool enabled = true,
  Brightness brightness = Brightness.light,
  Color? color,
}) async {
  await tester.pumpWidget(MaterialApp(
    theme: ThemeData(brightness: brightness),
    home: Scaffold(
      body: Align(
        alignment: Alignment.topLeft,
        child: SizedBox(
          width: 272,
          child: MessageBody(
            text: text,
            markdown: markdown,
            html: html,
            enabled: enabled,
            style: TextStyle(
              fontSize: 14,
              color: color ??
                  (brightness == Brightness.dark ? Colors.white : Colors.black),
            ),
          ),
        ),
      ),
    ),
  ));
  await tester.pumpAndSettle();
}

void main() {
  const sparkMention = '<spark-mention data-object-type="person" '
      'data-object-id="private-person-id">RoBot</spark-mention>';

  for (final enabled in [true, false]) {
    for (final field in ['text', 'markdown', 'html']) {
      testWidgets('renders spark mentions in $field with Markdown $enabled',
          (tester) async {
        await _pumpBody(tester,
            enabled: enabled,
            text: field == 'text' ? '$sparkMention Hi' : null,
            markdown: field == 'markdown' ? '$sparkMention Hi' : null,
            html: field == 'html' ? '<p>$sparkMention Hi</p>' : null);
        final rendered = _renderedText(tester);
        expect(rendered, contains('@RoBot Hi'));
        expect(rendered, isNot(contains('spark-mention')));
        expect(rendered, isNot(contains('private-person-id')));
        if (enabled) {
          expect(
              _renderedSpans(tester).any((span) =>
                  (span.text?.contains('@RoBot') ?? false) &&
                  span.style?.fontWeight == FontWeight.bold),
              isTrue);
        }
        expect(
            MessageBody.plainText(
                text: field == 'text' ? '$sparkMention Hi' : null,
                markdown: field == 'markdown' ? '$sparkMention Hi' : null,
                html: field == 'html' ? '<p>$sparkMention Hi</p>' : null),
            '@RoBot Hi');
      });
    }
  }

  testWidgets('already-prefixed spark mention labels keep a single at sign',
      (tester) async {
    const mention = '<spark-mention data-object-type="person" '
        'data-object-id="private-person-id">@RoBot</spark-mention>';
    await _pumpBody(tester, text: '$mention Hi');
    expect(_renderedText(tester), contains('@RoBot Hi'));
    expect(_renderedText(tester), isNot(contains('@@RoBot')));
    expect(MessageBody.plainText(text: '$mention Hi'), '@RoBot Hi');
  });

  for (final html in [
    '<pre><code>$sparkMention</code></pre>',
    '<code>$sparkMention</code>',
  ]) {
    testWidgets('HTML code preserves mention content in $html', (tester) async {
      await _pumpBody(tester, html: html);
      final rendered = _renderedText(tester);
      expect(rendered, contains('RoBot'));
      expect(rendered, isNot(contains('@RoBot')));
      expect(
          _renderedSpans(tester).any((span) =>
              (span.text?.contains('RoBot') ?? false) &&
              span.style?.fontFamily == 'monospace'),
          isTrue);
      expect(MessageBody.plainText(html: html), 'RoBot');
    });
  }

  for (final field in ['text', 'markdown', 'html']) {
    testWidgets(
        'spark mention labels in $field decode entities without creating markup',
        (tester) async {
      const mention = '<spark-mention data-object-id="private-person-id">'
          'R&amp;D *Bot* &lt;img src=x&gt;<script>hidden()</script>'
          '</spark-mention>';
      await _pumpBody(tester,
          text: field == 'text' ? '**Hello** $mention' : null,
          markdown: field == 'markdown' ? '**Hello** $mention' : null,
          html: field == 'html' ? '<strong>Hello</strong> $mention' : null);
      final rendered = _renderedText(tester);
      expect(rendered, contains('Hello @R&D *Bot* <img src=x>'));
      expect(rendered, isNot(contains('hidden()')));
      expect(rendered, isNot(contains('private-person-id')));
      expect(
          _renderedSpans(tester).any((span) =>
              span.text == 'Hello' &&
              span.style?.fontWeight == FontWeight.bold),
          isTrue);
      expect(find.byType(Image), findsNothing);
    });
  }

  testWidgets('spark mention examples in code and escaped markup stay literal',
      (tester) async {
    await _pumpBody(tester,
        markdown: '`$sparkMention`\n\n```text\n$sparkMention\n```\n\n'
            '    $sparkMention\n\n\\$sparkMention');
    final rendered = _renderedText(tester);
    expect(
        RegExp(RegExp.escape(sparkMention)).allMatches(rendered), hasLength(4));
    expect(rendered, isNot(contains('@RoBot')));
  });

  testWidgets('renders formatted markdown instead of its plain text fallback',
      (tester) async {
    await _pumpBody(tester,
        text: 'Plain fallback', markdown: '**Strong** and *emphasis*');
    expect(_renderedText(tester), contains('Strong and emphasis'));
    expect(_renderedText(tester), isNot(contains('Plain fallback')));
    expect(_renderedText(tester), isNot(contains('**')));
    expect(
        _renderedSpans(tester).any((span) =>
            span.text == 'Strong' && span.style?.fontWeight == FontWeight.bold),
        isTrue);
    expect(
        _renderedSpans(tester).any((span) =>
            span.text == 'emphasis' &&
            span.style?.fontStyle == FontStyle.italic),
        isTrue);
  });

  testWidgets('renders headings lists quotes inline code and tables',
      (tester) async {
    await _pumpBody(tester, markdown: '''# Heading

- First item
- Second item

> A quotation

Use `inline()` here.

| Name | Value |
| --- | --- |
| alpha | beta |
''');
    final rendered = _renderedText(tester);
    for (final value in [
      'Heading',
      'First item',
      'Second item',
      'A quotation',
      'inline()',
      'alpha',
      'beta',
    ]) {
      expect(rendered, contains(value));
    }
    expect(
        _renderedSpans(tester).any((span) =>
            span.toPlainText() == 'Heading' &&
            (span.style?.fontSize ?? 0) > 14),
        isTrue);
    expect(
        _renderedSpans(tester).any((span) =>
            span.toPlainText().contains('inline()') &&
            span.style?.fontFamily == 'monospace'),
        isTrue);
    expect(find.byType(Table), findsOneWidget);
    expect(tester.takeException(), isNull);
  });

  testWidgets('inline formatting inherits heading size and nested emphasis',
      (tester) async {
    await _pumpBody(tester,
        markdown:
            '# **Heading** [linked](https://example.com)\n\n**bold *italic***');
    final spans = _renderedSpans(tester);
    for (final value in ['Heading', 'linked']) {
      final span =
          spans.firstWhere((span) => span.text?.contains(value) ?? false);
      expect(span.style?.fontSize, greaterThan(14), reason: value);
      expect(span.style?.fontWeight, FontWeight.bold, reason: value);
    }
    final nested =
        spans.firstWhere((span) => span.text?.contains('italic') ?? false);
    expect(nested.style?.fontWeight, FontWeight.bold);
    expect(nested.style?.fontStyle, FontStyle.italic);
  });

  testWidgets('uses HTML rich content before plain text fallback',
      (tester) async {
    await _pumpBody(tester,
        text: 'fallback',
        markdown: '  ',
        html:
            '<p>Hello <strong>Webex</strong><br>next line &amp; more</p><ul><li>Item</li></ul>');
    final rendered = _renderedText(tester);
    expect(rendered, contains('Hello Webex'));
    expect(rendered, contains('next line & more'));
    expect(rendered, contains('Item'));
    expect(rendered, isNot(contains('<strong>')));
    expect(rendered, isNot(contains('fallback')));
    expect(
        _renderedSpans(tester).any((span) =>
            span.text == 'Webex' && span.style?.fontWeight == FontWeight.bold),
        isTrue);
  });

  testWidgets('uses text as markdown and preserves ordinary message newlines',
      (tester) async {
    await _pumpBody(tester, text: 'line one\nline two\n**important**');
    expect(_renderedText(tester), contains('line one\nline two'));
    expect(_renderedText(tester), contains('important'));
    expect(_renderedText(tester), isNot(contains('**important**')));
  });

  testWidgets('disabled mode shows plain text without interpreting markup',
      (tester) async {
    await _pumpBody(tester,
        enabled: false, text: 'Plain\n**literal**', markdown: '**Rich**');
    expect(_renderedText(tester), contains('Plain\n**literal**'));
    expect(_renderedText(tester), isNot(contains('Rich')));
    expect(find.byType(Table), findsNothing);
  });

  testWidgets('disabled mode falls back to raw markdown when text is blank',
      (tester) async {
    await _pumpBody(tester,
        enabled: false, text: ' ', markdown: '**Raw markdown**');
    expect(_renderedText(tester), contains('**Raw markdown**'));
  });

  testWidgets('disabled HTML-only messages are readable plain text',
      (tester) async {
    await _pumpBody(tester,
        enabled: false,
        html:
            '<p>First &amp; second</p><p>Next<br>line</p><script>hidden()</script>');
    final rendered = _renderedText(tester);
    expect(rendered, contains('First & second'));
    expect(rendered, contains('Next\nline'));
    expect(rendered, isNot(contains('<p>')));
    expect(rendered, isNot(contains('hidden()')));
  });

  for (final brightness in Brightness.values) {
    testWidgets('respects bubble foreground in ${brightness.name} theme',
        (tester) async {
      final color = brightness == Brightness.dark ? Colors.white : Colors.black;
      await _pumpBody(tester,
          brightness: brightness,
          color: color,
          markdown: 'paragraph\n\n# Heading\n\n> quote\n\n`code`');
      for (final value in ['paragraph', 'Heading', 'quote', 'code']) {
        final richText = tester
            .widgetList<RichText>(find.byType(RichText))
            .firstWhere((widget) => widget.text.toPlainText().contains(value));
        final matching = _spans(richText.text)
            .where((span) => span.text?.contains(value) ?? false);
        expect(matching, isNotEmpty);
        final effectiveColor = matching.first.style?.color ??
            (richText.text as TextSpan).style?.color;
        expect(effectiveColor, color, reason: value);
      }
    });
  }

  testWidgets('long code tables and URLs fit a 320px viewport', (tester) async {
    tester.view.physicalSize = const Size(320, 800);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);
    final long = List.filled(100, 'abcdef').join();
    await _pumpBody(tester, markdown: '''```text
$long
```

| Wide | Other |
| --- | --- |
| $long | $long |

https://example.com/$long
''');
    expect(_renderedText(tester), contains(long));
    expect(tester.takeException(), isNull);
    expect(
        tester.getSize(find.byType(MessageBody)).width, lessThanOrEqualTo(272));
    expect(
        tester
            .widgetList<SingleChildScrollView>(
                find.byType(SingleChildScrollView))
            .where((widget) => widget.scrollDirection == Axis.horizontal),
        isNotEmpty);
  });

  testWidgets('launches only safe web and email links', (tester) async {
    const channel = MethodChannel('plugins.flutter.io/url_launcher');
    final launched = <String>[];
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(channel, (call) async {
      if (call.method == 'launch') {
        launched.add((call.arguments as Map)['url'] as String);
      }
      return true;
    });
    addTearDown(() => TestDefaultBinaryMessengerBinding
        .instance.defaultBinaryMessenger
        .setMockMethodCallHandler(channel, null));
    await _pumpBody(tester, markdown: '''[web](https://example.com/path)

[mail](mailto:person@example.com)

[unsafe](javascript:alert)

[local](file:///etc/passwd)

[data](data:text/plain,hello)

[custom](webex://room)

[hostless](https:missing-host)

[recipientless](mailto:)
''');
    for (final label in [
      'web',
      'mail',
      'unsafe',
      'local',
      'data',
      'custom',
      'hostless',
      'recipientless'
    ]) {
      final spans = _renderedSpans(tester).where((span) => span.text == label);
      expect(spans, isNotEmpty, reason: label);
      for (final span in spans) {
        final recognizer = span.recognizer;
        if (recognizer is TapGestureRecognizer) recognizer.onTap?.call();
      }
      await tester.pump();
    }
    expect(launched, ['https://example.com/path', 'mailto:person@example.com']);
    expect(tester.takeException(), isNull);
  });

  testWidgets('message images are placeholders without automatic image loads',
      (tester) async {
    await _pumpBody(tester,
        markdown: '''![Remote diagram](https://example.com/private.png)

![Local file](file:///private/image.png)

![Inline image](data:image/png;base64,aaaa)
''');
    expect(_renderedText(tester), contains('Remote diagram'));
    expect(_renderedText(tester), contains('Local file'));
    expect(_renderedText(tester), contains('Inline image'));
    expect(find.byType(Image), findsNothing);
    expect(tester.takeException(), isNull);
  });

  testWidgets('empty rich fields fall through and empty messages are harmless',
      (tester) async {
    await _pumpBody(tester, markdown: '\n ', html: ' ', text: 'fallback');
    expect(_renderedText(tester), contains('fallback'));
    await _pumpBody(tester);
    expect(tester.takeException(), isNull);
  });
}
