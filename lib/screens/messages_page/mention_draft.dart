import 'package:flutter/widgets.dart';
import '../../core/services/room_participants.dart';
import 'mention_markup.dart';

class MentionQuery {
  final int start;
  final int end;
  final String text;
  const MentionQuery(this.start, this.end, this.text);
}

class _Mention {
  final int start;
  final int end;
  final RoomParticipant person;
  const _Mention(this.start, this.end, this.person);
}

/// The field stays readable; only explicit picker choices acquire identities.
/// Editing through any selected label revokes that mention instead of silently
/// retargeting a same-name person or reconstructing metadata from typed text.
class MentionDraftController extends TextEditingController {
  List<_Mention> _mentions = [];

  MentionQuery? get query {
    final cursor = selection.baseOffset;
    if (!selection.isValid ||
        !selection.isCollapsed ||
        cursor < 1 ||
        cursor > text.length ||
        (value.composing.isValid && !value.composing.isCollapsed)) {
      return null;
    }
    for (var at = cursor - 1; at >= 0; at--) {
      if (text[at] != '@' ||
          (at > 0 && !RegExp(r'[\s(]').hasMatch(text[at - 1]))) {
        continue;
      }
      if (_mentions.any((mention) => at >= mention.start && at < mention.end)) {
        return null;
      }
      final needle = text.substring(at + 1, cursor);
      if (needle.length > 80 ||
          needle.contains('\n') ||
          needle.contains('\r')) {
        return null;
      }
      return MentionQuery(at, cursor, needle);
    }
    return null;
  }

  @override
  set value(TextEditingValue next) {
    final old = super.value;
    if (old.text != next.text) {
      var prefix = 0;
      while (prefix < old.text.length &&
          prefix < next.text.length &&
          old.text[prefix] == next.text[prefix]) {
        prefix++;
      }
      // Repeated prefixes (notably the '@' of two adjacent mentions) can make
      // a text-only diff eat the next label. The caret anchors the edit: text
      // after its new position belongs to the unchanged suffix, not the edit.
      if (next.selection.isValid &&
          next.selection.isCollapsed &&
          next.selection.extentOffset < prefix) {
        prefix = next.selection.extentOffset;
      }
      var oldEnd = old.text.length;
      var newEnd = next.text.length;
      while (oldEnd > prefix &&
          newEnd > prefix &&
          old.text[oldEnd - 1] == next.text[newEnd - 1]) {
        oldEnd--;
        newEnd--;
      }
      final delta = newEnd - oldEnd;
      _mentions = [
        for (final mention in _mentions)
          if (oldEnd <= mention.start)
            _Mention(mention.start + delta, mention.end + delta, mention.person)
          else if (prefix >= mention.end)
            mention,
      ];
    }
    super.value = next;
  }

  void choose(RoomParticipant person) {
    final target = query;
    if (target == null) return;
    final label = '@${person.name}';
    value = TextEditingValue(
        text: text.replaceRange(target.start, target.end, '$label '),
        selection:
            TextSelection.collapsed(offset: target.start + label.length + 1));
    _mentions.add(_Mention(target.start, target.start + label.length, person));
    _mentions.sort((a, b) => a.start.compareTo(b.start));
    notifyListeners();
  }

  Map<String, dynamic> message({required String roomId, String? parentId}) {
    final message = <String, dynamic>{
      'roomId': roomId,
      'text': text,
      if (parentId != null && parentId.isNotEmpty) 'parentId': parentId,
    };
    final valid = _mentions
        .where((mention) =>
            mention.start >= 0 &&
            mention.end <= text.length &&
            text.substring(mention.start, mention.end) ==
                '@${mention.person.name}')
        .toList();
    if (valid.isEmpty) return message;
    final markdown = StringBuffer();
    var start = 0;
    for (final mention in valid) {
      markdown.write(escapeMessageMarkdown(text.substring(start, mention.start))
          .replaceAll('\n', '  \n'));
      markdown.write(
          '<@personId:${mention.person.personId}|${safeMentionLabel(mention.person.name)}>');
      start = mention.end;
    }
    markdown.write(
        escapeMessageMarkdown(text.substring(start)).replaceAll('\n', '  \n'));
    message['markdown'] = markdown.toString();
    return message;
  }
}
