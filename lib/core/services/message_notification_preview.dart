import 'package:characters/characters.dart';
import 'package:html/dom.dart' as dom;
import 'package:html/parser.dart' show parseFragment;
import 'package:markdown/markdown.dart' as markdown;

import '../../screens/messages_page/mention_markup.dart';

const _unavailable = 'Message content unavailable';
const _adaptiveCardType = 'application/vnd.microsoft.card.adaptive';
final _controlCharacters = RegExp(
    r'[\x00-\x08\x0e-\x1f\x7f-\x9f\u061c\u200e\u200f\u202a-\u202e\u2066-\u2069\ufeff]');
final _whitespace = RegExp(r'\s+');

bool _isAdaptiveCardAttachment(Object? attachment) =>
    attachment is Map && attachment['contentType'] == _adaptiveCardType;

String? notificationLabel(Object? value, {int limit = 80}) {
  if (value is! String || value.isEmpty) return null;
  final cleaned = (value.length > 1024 ? value.substring(0, 1024) : value)
      .replaceAll(_controlCharacters, '')
      .replaceAll(_whitespace, ' ')
      .trim();
  if (cleaned.isEmpty) return null;
  final graphemes = cleaned.characters;
  return graphemes.length <= limit
      ? cleaned
      : '${graphemes.take(limit - 1).join()}…';
}

String notificationRoomTitle(Object? roomTitle) =>
    notificationLabel(roomTitle, limit: 120) ?? 'Conversation';

String notificationMessageLine(Map<String, dynamic> message, Object? sender) {
  final name = notificationLabel(sender, limit: 48) ?? 'Someone';
  return '$name • ${messageNotificationPreview(message)}';
}

/// A bounded, plain-text body for an already verified incoming message.
String messageNotificationPreview(Map<String, dynamic> message) {
  for (final field in ['text', 'markdown', 'html']) {
    final value = message[field];
    if (value is! String || value.isEmpty) continue;
    // Webex messages are short. Bound parser work even for oversized input.
    const maxInputLength = 16384;
    final source = value.length > maxInputLength
        ? value.substring(0, maxInputLength)
        : value;
    String text;
    try {
      text = switch (field) {
        'markdown' => _htmlText(markdown.markdownToHtml(
            readableMentions(source, asMarkdown: true),
            extensionSet: markdown.ExtensionSet.gitHubFlavored,
          )),
        'html' => _htmlText(source),
        _ => readableMentions(source),
      };
    } on StackOverflowError {
      // A deeply nested rich-text document must not prevent delivery.
      continue;
    }
    text = text
        .replaceAll(_controlCharacters, '')
        .replaceAll(_whitespace, ' ')
        .trim();
    if (text.isNotEmpty) return _clipPreview(text);
  }
  final files = message['files'];
  final attachments = message['attachments'];
  final hasFiles = files is List &&
      files.whereType<String>().any((url) => url.trim().isNotEmpty);
  final items =
      attachments is List ? attachments.whereType<Map>() : const <Map>[];
  final hasCard = items.any(_isAdaptiveCardAttachment);
  final hasOtherAttachment = hasFiles ||
      items.any((item) => item.isNotEmpty && !_isAdaptiveCardAttachment(item));
  if (hasCard) {
    return hasOtherAttachment ? 'New card and attachment' : 'New card';
  }
  if (message['isVoiceClip'] == true) return 'New voice message';
  if (hasOtherAttachment) return 'New attachment';
  return _unavailable;
}

String _clipPreview(String text) {
  const limit = 240;
  if (text.length <= limit) return text;
  var end = 0;
  for (final grapheme in text.characters) {
    if (end + grapheme.length >= limit) break;
    end += grapheme.length;
  }
  return '${text.substring(0, end).trimRight()}…';
}

String _htmlText(String html) {
  const hidden = {
    'script',
    'style',
    'noscript',
    'template',
    'iframe',
    'object',
    'svg',
  };
  const boundaries = {
    'br',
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
    'th',
    'td',
    'hr',
  };
  final output = StringBuffer();

  void visit(dom.Node node) {
    if (node is dom.Text) {
      output.write(node.data);
      return;
    }
    if (node is dom.Element) {
      final tag = node.localName;
      if (hidden.contains(tag) || node.attributes.containsKey('hidden')) return;
      final separates = boundaries.contains(tag);
      if (separates) output.write(' ');
      if (tag == 'img') output.write(node.attributes['alt'] ?? '[Image]');
      if (tag == 'spark-mention') {
        final mention = readableMentions(node.outerHtml);
        if (mention.isNotEmpty) output.write(mention);
        return;
      }
      for (final child in node.nodes) {
        visit(child);
      }
      if (separates) output.write(' ');
    }
  }

  for (final child in parseFragment(html).nodes) {
    visit(child);
  }
  return output.toString();
}
