import 'dart:async';

import '../../../core/theme/material_compat.dart';
import 'package:flutter_markdown_plus/flutter_markdown_plus.dart';
import 'package:html/dom.dart' as dom;
import 'package:html/parser.dart' show parseFragment;
import 'package:html2md/html2md.dart' as html2md;
import 'package:url_launcher/url_launcher.dart';
import '../mention_markup.dart';

/// The message's text content only; attachments retain their authenticated path.
class MessageBody extends StatelessWidget {
  final String? text;
  final String? markdown;
  final String? html;
  final bool enabled;
  final TextStyle style;

  const MessageBody({
    super.key,
    this.text,
    this.markdown,
    this.html,
    required this.enabled,
    required this.style,
  });

  /// The same readable, unformatted fallback used by Copy and disabled mode.
  static String plainText({String? text, String? markdown, String? html}) {
    if (_hasContent(text)) return readableMentions(text!);
    if (_hasContent(markdown)) return readableMentions(markdown!);
    if (!_hasContent(html)) return '';

    final output = StringBuffer();
    void visit(dom.Node node) {
      if (node is dom.Text) {
        output.write(node.data);
      } else if (node is dom.Element) {
        final tag = node.localName;
        if (_hiddenHtmlTags.contains(tag)) return;
        if (tag == 'br') {
          output.writeln();
          return;
        }
        final block = _blockHtmlTags.contains(tag);
        if (block && output.isNotEmpty && !output.toString().endsWith('\n')) {
          output.writeln();
        }
        if (tag == 'img') output.write(node.attributes['alt'] ?? '[Image]');
        for (final child in node.nodes) {
          visit(child);
        }
        if (block) output.writeln();
      } else {
        for (final child in node.nodes) {
          visit(child);
        }
      }
    }

    visit(_readableHtml(html!));
    return output.toString().replaceAll(RegExp(r'\n{3,}'), '\n\n').trim();
  }

  static bool _hasContent(String? value) => value?.trim().isNotEmpty ?? false;

  static const _hiddenHtmlTags = {'script', 'style', 'noscript', 'template'};
  static const _blockHtmlTags = {
    'p',
    'div',
    'section',
    'article',
    'blockquote',
    'pre',
    'li',
    'ul',
    'ol',
    'h1',
    'h2',
    'h3',
    'h4',
    'h5',
    'h6',
    'tr',
    'hr',
  };

  static dom.DocumentFragment _readableHtml(String html) {
    final fragment = parseFragment(html);
    for (final element
        in fragment.querySelectorAll(_hiddenHtmlTags.join(','))) {
      element.remove();
    }
    for (final mention in fragment.querySelectorAll('spark-mention')) {
      var inCode = false;
      for (var ancestor = mention.parent;
          ancestor != null;
          ancestor = ancestor.parent) {
        if (ancestor.localName == 'pre' || ancestor.localName == 'code') {
          inCode = true;
          break;
        }
      }
      if (inCode) continue;
      // Set text, never inner HTML: decoded labels stay inert while the
      // converter applies the same emphasis as Webex's Markdown mention tokens.
      mention.replaceWith(dom.Element.tag('strong')
        ..text = readableMentions(mention.outerHtml));
    }
    return fragment;
  }

  String get _richText {
    if (_hasContent(markdown)) {
      return readableMentions(markdown!, asMarkdown: true);
    }
    if (_hasContent(html)) {
      final fragment = _readableHtml(html!);
      return html2md.convert(fragment.outerHtml,
          styleOptions: {'codeBlockStyle': 'fenced'});
    }
    return readableMentions(text ?? '', asMarkdown: true);
  }

  static Future<void> _openLink(String? href) async {
    final uri = Uri.tryParse(href ?? '');
    if (uri == null) return;
    final web =
        (uri.scheme == 'https' || uri.scheme == 'http') && uri.host.isNotEmpty;
    final email = uri.scheme == 'mailto' && uri.path.trim().isNotEmpty;
    if (!web && !email) return;
    try {
      await launchUrl(uri, mode: LaunchMode.externalApplication);
    } on Exception {
      // A missing platform handler must not break reading the conversation.
    }
  }

  @override
  Widget build(BuildContext context) {
    if (!enabled) {
      return Text(plainText(text: text, markdown: markdown, html: html),
          style: style);
    }

    final foreground = style.color ??
        DefaultTextStyle.of(context).style.color ??
        Theme.of(context).colorScheme.onSurface;
    final base = style.copyWith(color: foreground);
    final tinted = foreground.withValues(alpha: .06);
    final border = foreground.withValues(alpha: .22);
    TextStyle heading(double scale) => base.copyWith(
        fontSize: (base.fontSize ?? 14) * scale, fontWeight: FontWeight.bold);

    return MarkdownBody(
      data: _richText,
      // Selection handles consume long presses meant for the message menu.
      // Copy remains available there, for rich and plain messages alike.
      selectable: false,
      softLineBreak: true,
      fitContent: true,
      onTapLink: (_, href, __) => unawaited(_openLink(href)),
      imageBuilder: (_, __, alt) => Text(
          '[Image: ${_hasContent(alt) ? alt : 'attachment'}]',
          style: base.copyWith(fontStyle: FontStyle.italic)),
      styleSheet: MarkdownStyleSheet(
        p: base,
        a: TextStyle(color: foreground, decoration: TextDecoration.underline),
        h1: heading(1.5),
        h2: heading(1.35),
        h3: heading(1.2),
        h4: heading(1.1),
        h5: heading(1),
        h6: heading(1),
        em: const TextStyle(fontStyle: FontStyle.italic),
        strong: const TextStyle(fontWeight: FontWeight.bold),
        del: const TextStyle(decoration: TextDecoration.lineThrough),
        code: TextStyle(
            color: foreground,
            fontFamily: 'monospace',
            backgroundColor: tinted),
        blockquote: base,
        listBullet: base,
        checkbox: base,
        blockSpacing: 8,
        listIndent: 20,
        listBulletPadding: const EdgeInsets.only(right: 4),
        blockquotePadding:
            const EdgeInsets.symmetric(horizontal: 10, vertical: 6),
        blockquoteDecoration: BoxDecoration(
            color: tinted,
            border: Border(left: BorderSide(color: border, width: 3))),
        codeblockPadding: const EdgeInsets.all(8),
        codeblockDecoration: BoxDecoration(
            color: tinted, borderRadius: BorderRadius.circular(6)),
        tableHead: base.copyWith(fontWeight: FontWeight.bold),
        tableBody: base,
        tableColumnWidth: const IntrinsicColumnWidth(),
        tableBorder: TableBorder.all(color: border),
        tableCellsPadding:
            const EdgeInsets.symmetric(horizontal: 8, vertical: 5),
        tableHeadCellsPadding:
            const EdgeInsets.symmetric(horizontal: 8, vertical: 5),
        horizontalRuleDecoration:
            BoxDecoration(border: Border(top: BorderSide(color: border))),
      ),
    );
  }
}
