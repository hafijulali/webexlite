import 'package:html/parser.dart' show parseFragment;

String escapeMessageMarkdown(String text) => text.replaceAllMapped(
    RegExp(r'([\\`*_{}\[\]()#+.!|<>~=\-])'), (match) => '\\${match[0]}');

String safeMentionLabel(String name) => escapeMessageMarkdown(name
    .replaceAll(RegExp(r'[<>|\r\n\t]'), ' ')
    .replaceAll(RegExp(r'\s+'), ' ')
    .trim());

/// Webex's mention tokens are not standard Markdown/HTML. Display names, never
/// IDs, while keeping examples in code and explicitly escaped tokens literal.
String readableMentions(String source, {bool asMarkdown = false}) {
  final token = RegExp(
      r'''<@(?:personId|personEmail):[^<>\s|]+\|([^<>\r\n|]+)>|<@all>|<spark-mention\b(?:[^>"']|"[^"]*"|'[^']*')*>([\s\S]*?)</spark-mention\s*>''',
      caseSensitive: false);
  final fence = RegExp(r'^ {0,3}(`{3,}|~{3,})');
  final output = StringBuffer();
  String? fenceRun;
  bool escaped(int index) {
    var slashes = 0;
    while (index > 0 && source[--index] == '\\') {
      slashes++;
    }
    return slashes.isOdd;
  }

  var index = 0;
  while (index < source.length) {
    if (index == 0 || source[index - 1] == '\n') {
      final end = source.indexOf('\n', index);
      final lineEnd = end == -1 ? source.length : end;
      final line = source.substring(index, lineEnd);
      if (fenceRun == null && RegExp(r'^(?: {4}| {0,3}\t)').hasMatch(line)) {
        output.write(line);
        index = lineEnd;
        if (index < source.length) output.write(source[index++]);
        continue;
      }
      final run = fence.firstMatch(line)?.group(1);
      if (fenceRun != null) {
        if (run != null &&
            run[0] == fenceRun[0] &&
            run.length >= fenceRun.length &&
            line.substring(fence.firstMatch(line)!.end).trim().isEmpty) {
          fenceRun = null;
        }
        output.write(line);
        index = lineEnd;
        if (index < source.length) output.write(source[index++]);
        continue;
      }
      if (run != null) {
        fenceRun = run;
        output.write(line);
        index = lineEnd;
        if (index < source.length) output.write(source[index++]);
        continue;
      }
    }
    if (source[index] == '`' && !escaped(index)) {
      var endRun = index + 1;
      while (endRun < source.length && source[endRun] == '`') {
        endRun++;
      }
      final run = source.substring(index, endRun);
      var close = source.indexOf(run, endRun);
      while (close != -1 &&
          ((close > 0 && source[close - 1] == '`') ||
              (close + run.length < source.length &&
                  source[close + run.length] == '`'))) {
        close = source.indexOf(run, close + run.length);
      }
      if (close != -1) {
        output.write(source.substring(index, close + run.length));
        index = close + run.length;
        continue;
      }
    }
    final match = source[index] == '<' && !escaped(index)
        ? token.matchAsPrefix(source, index)
        : null;
    if (match != null) {
      final sparkLabel = match.group(2);
      final String name;
      if (sparkLabel != null) {
        // Parse only the label as inert text: attributes (including IDs) never
        // become display content, and decoded entities cannot inject Markdown.
        final fragment = parseFragment(sparkLabel);
        for (final hidden
            in fragment.querySelectorAll('script,style,noscript,template')) {
          hidden.remove();
        }
        name = (fragment.text ?? '').replaceAll(RegExp(r'\s+'), ' ').trim();
      } else {
        name = (match.group(1) ?? 'all').replaceAllMapped(
            RegExp(r'\\([\\`*_{}\[\]()#+.!|<>~=\-])'), (m) => m[1]!);
      }
      if (name.isEmpty) {
        index = match.end;
        continue;
      }
      final label = name.startsWith('@') ? name : '@$name';
      output.write(asMarkdown ? '**${escapeMessageMarkdown(label)}**' : label);
      index = match.end;
    } else {
      output.write(source[index++]);
    }
  }
  return output.toString();
}
