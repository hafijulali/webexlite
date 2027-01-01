import '../../core/theme/material_compat.dart';
import 'package:flutter_bloc/flutter_bloc.dart';
import 'package:flutter/services.dart';
import 'package:webexapis/routes/search/model.dart';

import '../../core/services/chat_sections.dart';
import '../search_page/bloc/search_bloc.dart';
import '../search_page/bloc/search_event.dart';
import '../search_page/bloc/search_state.dart';

enum QuickSwitcherKind { space, person, section }

class QuickSwitcherEntry {
  const QuickSwitcherEntry({
    required this.title,
    required this.subtitle,
    required this.kind,
    this.result,
    this.sectionId,
  });

  final String title;
  final String subtitle;
  final QuickSwitcherKind kind;
  final SearchResult? result;
  final String? sectionId;
}

List<QuickSwitcherEntry> quickSwitcherEntries(
    Iterable<SearchResult> results, Iterable<ChatSection> sections,
    {String query = ''}) {
  final normalized = query.trim().toLowerCase();
  bool matches(String value) =>
      normalized.isEmpty || value.toLowerCase().contains(normalized);
  final entries = <QuickSwitcherEntry>[];
  for (final result in results) {
    if (result.type != 'room' && result.type != 'person') continue;
    final title = result.type == 'person'
        ? _personTitle(result.data)
        : (result.data['title'] as String? ?? 'Conversation');
    if (!matches(title)) continue;
    entries.add(QuickSwitcherEntry(
      title: title,
      subtitle: result.type == 'person' ? 'Person' : 'Space',
      kind: result.type == 'person'
          ? QuickSwitcherKind.person
          : QuickSwitcherKind.space,
      result: result,
    ));
  }
  for (final section in sections) {
    if (!matches(section.name)) continue;
    entries.add(QuickSwitcherEntry(
      title: section.name,
      subtitle: 'Section',
      kind: QuickSwitcherKind.section,
      sectionId: section.id,
    ));
  }
  return entries;
}

String _personTitle(Map<String, dynamic> data) {
  final displayName = data['displayName'];
  if (displayName is String && displayName.trim().isNotEmpty) {
    return displayName.trim();
  }
  final name = [data['firstName'], data['lastName']]
      .whereType<String>()
      .map((part) => part.trim())
      .where((part) => part.isNotEmpty)
      .join(' ');
  if (name.isNotEmpty) return name;
  final nickname = data['nickName'];
  return nickname is String && nickname.trim().isNotEmpty
      ? nickname.trim()
      : 'Unknown person';
}

class QuickSwitcherDialog extends StatefulWidget {
  const QuickSwitcherDialog({
    super.key,
    required this.sections,
    required this.onOpen,
    required this.onOpenSection,
  });

  final List<ChatSection> sections;
  final ValueChanged<SearchResult> onOpen;
  final ValueChanged<String> onOpenSection;

  @override
  State<QuickSwitcherDialog> createState() => _QuickSwitcherDialogState();
}

class _QuickSwitcherDialogState extends State<QuickSwitcherDialog> {
  final _query = TextEditingController();
  late final FocusNode _queryFocus;
  int _selected = 0;

  @override
  void initState() {
    super.initState();
    _queryFocus = FocusNode(onKeyEvent: _onKeyEvent);
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (mounted) _queryFocus.requestFocus();
    });
  }

  @override
  void dispose() {
    _query.dispose();
    _queryFocus.dispose();
    super.dispose();
  }

  KeyEventResult _onKeyEvent(FocusNode node, KeyEvent event) {
    if (event is! KeyDownEvent) return KeyEventResult.ignored;
    final entries = _entries;
    if (event.logicalKey == LogicalKeyboardKey.escape) {
      Navigator.of(context).pop();
      return KeyEventResult.handled;
    }
    if (event.logicalKey == LogicalKeyboardKey.arrowDown) {
      if (entries.isNotEmpty) {
        setState(() => _selected = (_selected + 1) % entries.length);
      }
      return KeyEventResult.handled;
    }
    if (event.logicalKey == LogicalKeyboardKey.arrowUp) {
      if (entries.isNotEmpty) {
        setState(() =>
            _selected = (_selected - 1 + entries.length) % entries.length);
      }
      return KeyEventResult.handled;
    }
    if (event.logicalKey == LogicalKeyboardKey.enter && entries.isNotEmpty) {
      _activate(entries[_selected.clamp(0, entries.length - 1)]);
      return KeyEventResult.handled;
    }
    return KeyEventResult.ignored;
  }

  List<QuickSwitcherEntry> get _entries =>
      switch (context.read<SearchBloc>().state) {
        SearchLoaded(:final results) =>
          quickSwitcherEntries(results, widget.sections, query: _query.text),
        _ =>
          quickSwitcherEntries(const [], widget.sections, query: _query.text),
      };

  void _search(String value) {
    setState(() => _selected = 0);
    context.read<SearchBloc>().add(PerformSearch(value));
  }

  void _activate(QuickSwitcherEntry entry) {
    Navigator.of(context).pop();
    if (entry.kind == QuickSwitcherKind.section) {
      final id = entry.sectionId;
      if (id != null) widget.onOpenSection(id);
    } else if (entry.result case final result?) {
      widget.onOpen(result);
    }
  }

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final colors = theme.colorScheme;
    return Dialog(
      insetPadding: const EdgeInsets.all(24),
      child: BlocBuilder<SearchBloc, SearchState>(
        builder: (context, state) {
          final entries = _entries;
          if (_selected >= entries.length) _selected = 0;
          return ConstrainedBox(
            constraints: const BoxConstraints(maxWidth: 660),
            child: Padding(
              padding: const EdgeInsets.all(24),
              child: Column(
                mainAxisSize: MainAxisSize.min,
                crossAxisAlignment: CrossAxisAlignment.stretch,
                children: [
                  Text('Quick switcher', style: theme.textTheme.titleLarge),
                  const SizedBox(height: 14),
                  TextField(
                    key: const ValueKey('quick-switcher-query'),
                    controller: _query,
                    focusNode: _queryFocus,
                    onChanged: _search,
                    decoration: const InputDecoration(
                      hintText: 'Search spaces, people, and sections',
                      prefixIcon: Icon(Icons.search),
                      border: OutlineInputBorder(),
                      isDense: true,
                    ),
                  ),
                  const SizedBox(height: 12),
                  if (entries.isEmpty)
                    Padding(
                      padding: const EdgeInsets.symmetric(vertical: 20),
                      child: Text(
                        _query.text.isEmpty ? 'No recent items' : 'No matches',
                        textAlign: TextAlign.center,
                        style: theme.textTheme.bodyMedium?.copyWith(
                          color: colors.onSurfaceVariant,
                        ),
                      ),
                    )
                  else
                    ConstrainedBox(
                      constraints: const BoxConstraints(maxHeight: 240),
                      child: ListView.builder(
                        shrinkWrap: true,
                        itemCount: entries.length,
                        itemBuilder: (context, index) {
                          final entry = entries[index];
                          final selected = index == _selected;
                          return Padding(
                            padding: const EdgeInsets.only(bottom: 4),
                            child: Material(
                              color: selected
                                  ? colors.primaryContainer
                                  : Colors.transparent,
                              borderRadius: BorderRadius.circular(10),
                              child: ListTile(
                                dense: true,
                                selected: selected,
                                shape: RoundedRectangleBorder(
                                  borderRadius: BorderRadius.circular(10),
                                ),
                                leading: Icon(switch (entry.kind) {
                                  QuickSwitcherKind.space =>
                                    Icons.chat_bubble_outline,
                                  QuickSwitcherKind.person =>
                                    Icons.person_outline,
                                  QuickSwitcherKind.section =>
                                    Icons.folder_outlined,
                                }),
                                title: Text(entry.title,
                                    maxLines: 1,
                                    overflow: TextOverflow.ellipsis),
                                subtitle: Text(entry.subtitle),
                                onTap: () => _activate(entry),
                              ),
                            ),
                          );
                        },
                      ),
                    ),
                  const Divider(height: 28),
                  Row(
                    children: [
                      IconButton(
                        tooltip: 'Previous result',
                        onPressed: entries.isEmpty
                            ? null
                            : () => setState(() => _selected =
                                (_selected - 1 + entries.length) %
                                    entries.length),
                        icon: const Icon(Icons.keyboard_arrow_up),
                      ),
                      IconButton(
                        tooltip: 'Next result',
                        onPressed: entries.isEmpty
                            ? null
                            : () => setState(() =>
                                _selected = (_selected + 1) % entries.length),
                        icon: const Icon(Icons.keyboard_arrow_down),
                      ),
                      const Spacer(),
                      OutlinedButton(
                        onPressed: () => Navigator.of(context).pop(),
                        child: const Text('Close  Esc'),
                      ),
                      const SizedBox(width: 10),
                      FilledButton.icon(
                        onPressed: entries.isEmpty
                            ? null
                            : () => _activate(entries[
                                _selected.clamp(0, entries.length - 1)]),
                        icon: const Icon(Icons.open_in_new),
                        label: const Text('Open  ↵'),
                      ),
                    ],
                  ),
                ],
              ),
            ),
          );
        },
      ),
    );
  }
}
