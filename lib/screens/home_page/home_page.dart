import 'dart:async';

import '../../custom/widgets/workspace_list.dart';
import '../../core/services/teams_cache.dart';
import '../../core/services/history_snapshot_pages.dart';
import '../../core/theme/material_compat.dart';
import 'package:flutter_bloc/flutter_bloc.dart';
import 'package:flutter/services.dart';
import 'package:flutter/rendering.dart' show RenderAbstractViewport;
import 'package:hive_ce_flutter/hive_flutter.dart';
import 'package:webexapis/core/apiexception.dart';
import 'package:webexapis/routes/rooms/model.dart';
import 'package:webexapis/routes/search/model.dart';
import 'package:webexapis/routes/messages/model.dart';
import 'package:webexapis/webexapis.dart';

import '../../core/constants/constants.dart';
import '../../core/services/app_logging.dart';
import '../../core/services/message_notifications.dart';
import '../../core/services/chat_sections.dart';
import '../../core/services/focused_chats.dart';
import '../../core/services/webex_rest_transport.dart';
import '../../init.dart';
import '../ai_page/ai_page.dart';
import '../calls_page/calls_page.dart';
import '../calls_page/bloc/calls_bloc.dart';
import '../calls_page/bloc/calls_event.dart';
import '../meetings_page/bloc/meetings_bloc.dart';
import '../meetings_page/bloc/meetings_event.dart';
import '../meetings_page/meetings_page.dart';
import '../messages_page/bloc/messages_bloc.dart';
import '../messages_page/messages_page.dart';
import '../messages_page/widgets/message_body.dart';
import '../rooms_page/bloc/rooms_bloc.dart';
import '../rooms_page/bloc/rooms_event.dart';
import '../rooms_page/rooms_page.dart';
import '../search_page/bloc/search_bloc.dart';
import '../search_page/bloc/search_event.dart';
import '../search_page/bloc/search_state.dart';
import '../search_page/search_filters.dart';
import 'quick_switcher.dart';
import '../teams_page/teams_page.dart';

class HomePage extends StatefulWidget {
  const HomePage({super.key, this.notifications, this.onStartupPagePainted});
  final VoidCallback? onStartupPagePainted;
  final MessageNotifications? notifications;

  @override
  State<HomePage> createState() => _HomePageState();
}

class _HomePageState extends State<HomePage> {
  static const _aiIndex = 4;

  final _searchController = TextEditingController();
  final _searchFocusNode = FocusNode();
  final _searchMenuController = MenuController();
  final _pageStorage = PageStorageBucket();
  final _visited = <int>{};
  Room? _selectedRoom;
  Message? _initialMessage;
  int _messageSelection = 0;
  late int _index;
  bool _favoritesOnly = true;
  bool _unreadOnly = false;
  String? _sectionId;
  String? _activitySection;
  final _selectedSectionKey = GlobalKey();

  String get _selectedSectionId =>
      _activitySection ??
      switch ((
        _sectionId,
        _unreadOnly,
        _focusedOnly,
        _favoritesOnly,
        _savedOnly,
        _remindersOnly
      )) {
        (final id?, _, _, _, _, _) => 'custom:$id',
        (_, true, _, _, _, _) => 'builtin:Unread',
        (_, _, true, _, _, _) => 'builtin:Focused',
        (_, _, _, true, _, _) => 'builtin:Favorites',
        (_, _, _, _, true, _) => 'builtin:Saved',
        (_, _, _, _, _, true) => 'builtin:Reminders',
        _ => 'builtin:All',
      };

  void _revealSelectedSection() {
    WidgetsBinding.instance.addPostFrameCallback((_) {
      final chipContext = _selectedSectionKey.currentContext;
      if (!mounted || chipContext == null) return;
      final target = chipContext.findRenderObject();
      final scrollable = Scrollable.maybeOf(chipContext, axis: Axis.horizontal);
      if (target == null ||
          scrollable == null ||
          !scrollable.position.hasContentDimensions) {
        return;
      }
      final viewport = RenderAbstractViewport.maybeOf(target);
      if (viewport == null) return;
      final position = scrollable.position;
      final start = viewport.getOffsetToReveal(target, 0).offset;
      final end = viewport.getOffsetToReveal(target, 1).offset;
      final offset = position.pixels < end
          ? end
          : position.pixels > start
              ? start
              : position.pixels;
      final destination =
          offset.clamp(position.minScrollExtent, position.maxScrollExtent);
      if ((destination - position.pixels).abs() < 1) return;
      unawaited(position.animateTo(destination,
          duration: const Duration(milliseconds: 180), curve: Curves.easeOut));
    });
  }

  bool _focusedOnly = false;
  bool _savedOnly = false;
  bool _remindersOnly = false;
  Set<String> _savedMessageIds = const {};
  int _sectionGeneration = currentAccountGeneration;
  Object? _sectionStore = accountPreferencesDatabase;
  bool _mobileConversation = false;
  int _selectionGeneration = 0;
  late MessageNotifications _notifications;
  Listenable? _blockedRooms;
  bool _quickSwitcherOpen = false;

  Future<void> _showSearchFilters() async {
    final bloc = context.read<SearchBloc>();
    final current = bloc.state;
    var filters =
        current is SearchLoaded ? current.filters : const SearchFilters();
    var calendarOpen = false;
    DateTime? rangeStart;
    _searchMenuController.close();
    final result = await showDialog<SearchFilters>(
      context: context,
      builder: (dialogContext) => StatefulBuilder(
        builder: (context, update) {
          final dates = MaterialLocalizations.of(context);
          return AlertDialog(
            title: const Text('Search filters'),
            scrollable: true,
            titlePadding: const EdgeInsets.fromLTRB(24, 24, 24, 12),
            contentPadding: const EdgeInsets.fromLTRB(24, 0, 24, 12),
            actionsPadding: const EdgeInsets.fromLTRB(24, 0, 24, 16),
            content: Column(
              mainAxisSize: MainAxisSize.min,
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                SingleChildScrollView(
                  scrollDirection: Axis.horizontal,
                  child: Row(spacing: 8, children: [
                    for (final entry in const {
                      'room': 'Spaces',
                      'person': 'People',
                      'message': 'Messages',
                    }.entries)
                      FilterChip(
                        label: Text(entry.value),
                        selected: filters.types.contains(entry.key),
                        onSelected: (selected) => update(() {
                          final types = {...filters.types};
                          if (selected) {
                            types.add(entry.key);
                          } else {
                            types.remove(entry.key);
                          }
                          filters = SearchFilters(
                              types: types,
                              from: filters.from,
                              through: filters.through);
                        }),
                      ),
                  ]),
                ),
                const SizedBox(height: 12),
                TextButton.icon(
                  style: TextButton.styleFrom(
                    padding: const EdgeInsetsDirectional.only(end: 12),
                    alignment: AlignmentDirectional.centerStart,
                  ),
                  icon: const Icon(Icons.date_range_outlined),
                  label: Text(filters.from == null || filters.through == null
                      ? 'Date range'
                      : '${dates.formatCompactDate(filters.from!)} – '
                          '${dates.formatCompactDate(filters.through!)}'),
                  onPressed: () => update(() {
                    calendarOpen = !calendarOpen;
                    rangeStart = null;
                  }),
                ),
                if (calendarOpen) ...[
                  const SizedBox(height: 12),
                  Text(rangeStart != null
                      ? 'Select end date'
                      : 'Select start date'),
                  SizedBox(
                    width: 320,
                    child: CalendarDatePicker(
                      key: ValueKey(rangeStart),
                      initialDate: rangeStart ?? filters.from ?? DateTime.now(),
                      firstDate: rangeStart ?? DateTime(2000),
                      lastDate: DateTime.now(),
                      onDateChanged: (date) => update(() {
                        if (rangeStart == null) {
                          rangeStart = date;
                          return;
                        }
                        filters = SearchFilters(
                          types: filters.types,
                          from: rangeStart,
                          through: DateTime(date.year, date.month, date.day + 1)
                              .subtract(const Duration(microseconds: 1)),
                        );
                        calendarOpen = false;
                        rangeStart = null;
                      }),
                    ),
                  ),
                ],
              ],
            ),
            actions: [
              TextButton(
                onPressed: filters.isDefault
                    ? null
                    : () => update(() {
                          filters = const SearchFilters();
                          calendarOpen = false;
                          rangeStart = null;
                        }),
                child: const Text('Clear'),
              ),
              TextButton(
                onPressed: () => Navigator.pop(dialogContext),
                child: const Text('Cancel'),
              ),
              FilledButton(
                onPressed: rangeStart != null
                    ? null
                    : () => Navigator.pop(dialogContext, filters),
                child: const Text('Apply'),
              ),
            ],
          );
        },
      ),
    );
    if (!mounted || result == null || bloc.isClosed) return;
    _searchFocusNode.requestFocus();
    bloc.add(UpdateSearchFilters(result));
  }

  Future<void> _showQuickSwitcher() async {
    final api = context.read<WebexApis?>();
    if (_quickSwitcherOpen || api == null) return;
    setState(() => _quickSwitcherOpen = true);
    final sections = ChatSections.capture();
    try {
      await showDialog<void>(
        context: context,
        builder: (_) => BlocProvider(
          create: (_) => SearchBloc(webexApis: api),
          child: QuickSwitcherDialog(
            sections: sections.sections,
            onOpen: (result) => _openSearchResult(result),
            onOpenSection: _openSection,
          ),
        ),
      );
    } finally {
      if (mounted) setState(() => _quickSwitcherOpen = false);
    }
  }

  void _openSection(String id) {
    setState(() {
      _activitySection = null;
      _sectionId = id;
      _favoritesOnly = false;
      _unreadOnly = false;
      _focusedOnly = false;
      _savedOnly = false;
      _remindersOnly = false;
    });
    _navigate(0);
    _revealSelectedSection();
  }

  KeyEventResult _handleWorkspaceKey(FocusNode node, KeyEvent event) {
    if (event is! KeyDownEvent || _quickSwitcherOpen) {
      return KeyEventResult.ignored;
    }
    final shortcut = HardwareKeyboard.instance.isMetaPressed ||
        HardwareKeyboard.instance.isControlPressed;
    if (shortcut && event.logicalKey == LogicalKeyboardKey.keyK) {
      _showQuickSwitcher();
      return KeyEventResult.handled;
    }
    return KeyEventResult.ignored;
  }

  void _onBlockedRoomsChanged() {
    final room = _selectedRoom;
    if (room != null && isRoomBlocked(room.id)) _closeConversation();
  }

  @override
  void initState() {
    super.initState();
    _index = currentPageIndex.clamp(0, _aiIndex);
    _visited.add(_index);
    if (_index == 0) _observeInboxPaint();
    if (_index == _aiIndex) _afterPagePaint(_aiIndex);
    _notifications = widget.notifications ?? messageNotifications;
    _notifications.addListener(_notificationClicked);
    final blocks = blockDatabase;
    if (blocks != null && blocks.isOpen) {
      _blockedRooms = blocks.listenable()..addListener(_onBlockedRoomsChanged);
    }
    _notificationClicked();
  }

  @override
  void dispose() {
    _notifications.removeListener(_notificationClicked);
    _blockedRooms?.removeListener(_onBlockedRoomsChanged);
    _searchController.dispose();
    _searchFocusNode.dispose();
    super.dispose();
  }

  void _notificationClicked() {
    final intent = _notifications.pending;
    // Logout also invalidates pending navigation before any await completes.
    final selection = ++_selectionGeneration;
    if (intent == null) return;
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (mounted && selection == _selectionGeneration) {
        _openNotification(intent, selection);
      }
    });
    WidgetsBinding.instance.ensureVisualUpdate();
  }

  Future<void> _openNotification(
      NotificationIntent intent, int selection) async {
    final api = context.read<WebexApis?>();
    if (api == null || !_notifications.isCurrent(intent, api)) return;
    _notifications.consume(intent);
    final room = await _notifications.resolveRoom(intent, api);
    if (!mounted ||
        selection != _selectionGeneration ||
        !identical(api, context.read<WebexApis?>()) ||
        !_notifications.isCurrent(intent, api)) {
      return;
    }
    if (room == null) {
      ScaffoldMessenger.of(context).showSnackBar(const SnackBar(
        content: Text('Could not open this conversation.'),
      ));
      return;
    }
    // Keep a single responsive workspace; dismiss Settings/profile/dialog routes
    // above it rather than pushing an unrelated standalone MessagesPage.
    final shellRoute = ModalRoute.of(context);
    Navigator.of(context).popUntil((route) => identical(route, shellRoute));
    _clearSearch();
    _navigate(0);
    _openRoom(room);
  }

  void _observeInboxPaint() {
    if (widget.onStartupPagePainted == null) return;
    context.read<RoomsBloc>().initialCachePainted.then((_) {
      if (mounted && _index == 0) widget.onStartupPagePainted?.call();
    });
  }

  Future<void> _afterPagePaint(int index) async {
    await afterHistoryFrame();
    if (mounted && _index == index) widget.onStartupPagePainted?.call();
  }

  void _navigate(int index) {
    ++_selectionGeneration;
    setState(() {
      _index = index;
      _visited.add(index);
      currentPageIndex = index;
    });
    if (index == 0) _observeInboxPaint();
    if (index == _aiIndex) _afterPagePaint(_aiIndex);
  }

  void _openWorkspaceRoute(String route) {
    ++_selectionGeneration;
    Navigator.pushNamed(context, route);
  }

  void _refresh() {
    switch (_index) {
      case 0:
        context.read<RoomsBloc>().add(const LoadRooms(forceRefresh: true));
        break;
      case 1:
        context.read<CallsBloc>().add(const LoadCalls(forceRefresh: true));
        break;
      case 2:
        context
            .read<MeetingsBloc>()
            .add(const LoadMeetings(forceRefresh: true));
        break;
    }
  }

  Widget _conversation(Room room,
      {required bool embedded, required bool active}) {
    final api = context.read<WebexApis?>()!;
    return BlocProvider<MessagesBloc>(
      key: ValueKey(
          '${room.id}:${_initialMessage?.id ?? ''}:$_messageSelection:${_savedMessageIds.isNotEmpty}'),
      create: (_) => MessagesBloc(webexApis: api),
      child: MessagesPage(
        key: ValueKey('messages-${room.id}'),
        room: room,
        roomId: room.id,
        roomTitle: room.title,
        roomType: room.type,
        initialMessage: _initialMessage,
        savedMessageIds: _savedMessageIds.isEmpty ? null : _savedMessageIds,
        embedded: embedded,
        isActive: active,
        notifications: _notifications,
        onBack: _closeConversation,
      ),
    );
  }

  void _closeConversation() {
    ++_selectionGeneration;
    setState(() {
      _selectedRoom = null;
      _initialMessage = null;
      _savedMessageIds = const {};
      _mobileConversation = false;
    });
  }

  void _openRoom(Room room,
      {Message? initialMessage, Set<String> savedMessageIds = const {}}) {
    if (isRoomBlocked(room.id)) return;
    unawaited(recordFocusedChat(room.id).catchError((Object _) {}));
    ++_selectionGeneration;
    FocusScope.of(context).unfocus();
    setState(() {
      _selectedRoom = room;
      _initialMessage = initialMessage;
      _savedMessageIds = savedMessageIds;
      if (initialMessage != null) ++_messageSelection;
      _mobileConversation = true;
    });
  }

  void _clearSearch() {
    _searchMenuController.close();
    setState(_searchController.clear);
    context.read<SearchBloc>().add(const PerformSearch(''));
  }

  static const _builtInSections = {
    'All': 'All',
    'Unread': 'Unread',
    'Focused': 'Focused',
    'Favorites': 'Favorites',
    'Saved': 'Saved',
    'Reminders': 'Reminders',
    'Drafts': 'Drafts',
    'Mentions': 'Mentions',
  };

  Map<String, String> _sectionLabels(ChatSections store) => {
        for (final entry in _builtInSections.entries)
          'builtin:${entry.key}': entry.value,
        for (final section in store.sections)
          'custom:${section.id}': section.name,
      };

  void _selectChatSection(String id) {
    setState(() {
      _activitySection = switch (id) {
        'builtin:Drafts' || 'builtin:Mentions' => id,
        _ => null,
      };
      _sectionId = id.startsWith('custom:') ? id.substring(7) : null;
      _unreadOnly = id == 'builtin:Unread';
      _focusedOnly = id == 'builtin:Focused';
      _favoritesOnly = id == 'builtin:Favorites';
      _savedOnly = id == 'builtin:Saved';
      _remindersOnly = id == 'builtin:Reminders';
    });
    _revealSelectedSection();
  }

  Future<void> _manageSections() async {
    final store = ChatSections.capture();
    if (!store.isCurrent) {
      ScaffoldMessenger.of(context).showSnackBar(
          const SnackBar(content: Text('Section storage is unavailable.')));
      return;
    }
    var order = store.order(_sectionLabels(store).keys);
    final pinned = store.pinned;
    String? selected;
    await showDialog<void>(
      context: context,
      builder: (dialogContext) => StatefulBuilder(builder: (context, update) {
        final labels = _sectionLabels(store);
        final custom = {
          for (final section in store.sections) 'custom:${section.id}': section
        };
        return AlertDialog(
          title: const Text('Manage sections'),
          content: SizedBox(
            width: 380,
            height: 340,
            child: ReorderableListView.builder(
              itemCount: order.length,
              buildDefaultDragHandles: false,
              onReorderItem: (from, to) => update(() {
                order.insert(to, order.removeAt(from));
              }),
              itemBuilder: (context, index) {
                final id = order[index];
                final section = custom[id];
                return ListTile(
                  key: ValueKey(id),
                  leading: ReorderableDragStartListener(
                      index: index, child: const Icon(Icons.drag_handle)),
                  title: Text(labels[id] ?? id),
                  onTap: () => update(() => selected = id),
                  selected: selected == id,
                  trailing: Row(
                    mainAxisSize: MainAxisSize.min,
                    children: [
                      if (section != null)
                        IconButton(
                          tooltip: 'Rename section',
                          icon: const Icon(Icons.edit_outlined),
                          onPressed: () async {
                            await _createSection(section: section);
                            if (context.mounted) update(() {});
                          },
                        ),
                      if (section != null)
                        IconButton(
                          tooltip: 'Delete section',
                          icon: const Icon(Icons.delete_outline),
                          onPressed: () => _confirmDeleteSection(
                            section,
                            store,
                            onDeleted: () {
                              if (!dialogContext.mounted) return;
                              update(() {
                                order.remove(id);
                                pinned.remove(id);
                                if (selected == id) selected = null;
                              });
                            },
                          ),
                        ),
                      IconButton(
                        tooltip: pinned.contains(id)
                            ? 'Unpin section'
                            : 'Pin section',
                        icon: Icon(pinned.contains(id)
                            ? Icons.push_pin
                            : Icons.push_pin_outlined),
                        onPressed: () => update(() {
                          if (!pinned.remove(id)) pinned.add(id);
                        }),
                      ),
                    ],
                  ),
                );
              },
            ),
          ),
          actions: [
            TextButton.icon(
                icon: const Icon(Icons.add),
                label: const Text('Add section'),
                onPressed: () async {
                  await _createSection(select: false);
                  if (context.mounted) {
                    update(() {
                      order =
                          {...order, ..._sectionLabels(store).keys}.toList();
                    });
                  }
                }),
            TextButton(
              onPressed: () => Navigator.pop(dialogContext),
              child: const Text('Cancel'),
            ),
            FilledButton(
              onPressed: () async {
                try {
                  await store.saveLayout(order, pinned);
                  if (mounted && store.isCurrent && selected != null) {
                    _selectChatSection(selected!);
                  }
                  if (dialogContext.mounted) Navigator.pop(dialogContext);
                } catch (_) {
                  if (dialogContext.mounted) {
                    ScaffoldMessenger.of(dialogContext).showSnackBar(
                        const SnackBar(
                            content: Text('Could not save section order.')));
                  }
                }
              },
              child: const Text('Done'),
            ),
          ],
        );
      }),
    );
  }

  Future<void> _createSection(
      {ChatSection? section, bool select = true}) async {
    final store = ChatSections.capture();
    if (!store.isCurrent) {
      ScaffoldMessenger.of(context).showSnackBar(
          const SnackBar(content: Text('Section storage is unavailable.')));
      return;
    }
    final api = context.read<WebexApis?>();
    var name = section?.name ?? '';
    String? error;
    bool saving = false;
    final id = await showDialog<String>(
      context: context,
      builder: (dialogContext) => StatefulBuilder(builder: (context, update) {
        Future<void> submit() async {
          if (saving) return;
          if (!mounted ||
              !store.isCurrent ||
              !identical(api, this.context.read<WebexApis?>())) {
            if (dialogContext.mounted &&
                ModalRoute.of(dialogContext)?.isCurrent == true) {
              Navigator.pop(dialogContext);
            }
            return;
          }
          update(() => saving = true);
          try {
            final String id;
            if (section == null) {
              id = await store.create(name);
            } else {
              await store.rename(section, name);
              id = section.id;
            }
            if (dialogContext.mounted &&
                ModalRoute.of(dialogContext)?.isCurrent == true) {
              Navigator.pop(dialogContext, store.isCurrent ? id : null);
            }
          } catch (e) {
            if (dialogContext.mounted &&
                store.isCurrent &&
                ModalRoute.of(dialogContext)?.isCurrent == true) {
              update(() {
                saving = false;
                error = e is FormatException
                    ? e.message
                    : 'Could not save section.';
              });
            }
          }
        }

        return AlertDialog(
          title: Text(section == null ? 'Create section' : 'Rename section'),
          content: TextFormField(
            initialValue: name,
            key: const ValueKey('section-name'),
            onChanged: (value) => name = value,
            autofocus: true,
            maxLength: 60,
            decoration: InputDecoration(
                labelText: 'Section name', errorText: error, errorMaxLines: 4),
            onFieldSubmitted: (_) => submit(),
          ),
          actions: [
            TextButton(
                onPressed: saving ? null : () => Navigator.pop(dialogContext),
                child: const Text('Cancel')),
            FilledButton(
                onPressed: saving ? null : submit,
                child: Text(section == null ? 'Create' : 'Save')),
          ],
        );
      }),
    );
    if (select &&
        section == null &&
        mounted &&
        id != null &&
        store.pinned.contains('custom:$id') &&
        store.isCurrent &&
        identical(api, context.read<WebexApis?>())) {
      setState(() {
        _activitySection = null;
        _sectionId = id;
        _favoritesOnly = false;
        _unreadOnly = false;
        _focusedOnly = false;
        _savedOnly = false;
        _remindersOnly = false;
      });
    }
  }

  Future<void> _sectionMenu(ChatSection section, Offset position) async {
    final store = ChatSections.capture();
    final api = context.read<WebexApis?>();
    bool isCurrent() =>
        mounted &&
        store.isCurrent &&
        identical(api, context.read<WebexApis?>());
    if (!isCurrent() ||
        const ['all', 'favorites', 'unread', '+']
            .contains(section.id.toLowerCase())) {
      return;
    }
    final overlay = Overlay.of(context).context.findRenderObject() as RenderBox;
    final action = await showMenu<bool>(
      context: context,
      position: RelativeRect.fromRect(
          Rect.fromLTWH(position.dx, position.dy, 0, 0),
          Offset.zero & overlay.size),
      items: const [
        PopupMenuItem(
            value: true,
            child: Row(children: [
              Icon(Icons.delete_outline, size: 20),
              SizedBox(width: 12),
              Text('Delete section'),
            ]))
      ],
    );
    if (!mounted || action != true || !isCurrent()) return;
    await _confirmDeleteSection(section, store);
  }

  Future<void> _confirmDeleteSection(ChatSection section, ChatSections store,
      {VoidCallback? onDeleted}) async {
    final api = context.read<WebexApis?>();
    bool isCurrent() =>
        mounted &&
        store.isCurrent &&
        identical(api, context.read<WebexApis?>());
    if (!isCurrent()) return;
    var saving = false;
    String? error;
    await showDialog<void>(
        context: context,
        builder: (dialogContext) => StatefulBuilder(builder: (context, update) {
              Future<void> remove() async {
                if (saving) return;
                if (!isCurrent()) {
                  Navigator.pop(dialogContext);
                  return;
                }
                update(() => saving = true);
                try {
                  await store.delete(section);
                  if (!isCurrent()) return;
                  setState(() {
                    if (_sectionId == section.id) {
                      _sectionId = null;
                      _favoritesOnly = false;
                      _unreadOnly = false;
                    }
                  });
                  onDeleted?.call();
                  if (dialogContext.mounted &&
                      ModalRoute.of(dialogContext)?.isCurrent == true) {
                    Navigator.pop(dialogContext);
                  }
                } catch (_) {
                  if (isCurrent() &&
                      dialogContext.mounted &&
                      ModalRoute.of(dialogContext)?.isCurrent == true) {
                    update(() {
                      saving = false;
                      error = 'Could not delete section.';
                    });
                  }
                }
              }

              return AlertDialog(
                title: const Text('Delete section?'),
                content: Text(error ??
                    'Delete "${section.name}"? Your chats will be kept. Favorites are unchanged.'),
                actions: [
                  TextButton(
                      onPressed:
                          saving ? null : () => Navigator.pop(dialogContext),
                      child: const Text('Cancel')),
                  FilledButton(
                      onPressed: saving ? null : remove,
                      child: const Text('Delete')),
                ],
              );
            }));
  }

  Future<void> _openSearchResult(SearchResult result) async {
    final selection = ++_selectionGeneration;
    final api = context.read<WebexApis?>();
    final account = currentAccountGeneration;
    bool current() =>
        mounted &&
        selection == _selectionGeneration &&
        account == currentAccountGeneration &&
        identical(api, context.read<WebexApis?>());
    final personTap = result.type == 'person' && appDebugLoggingEnabled
        ? (Stopwatch()..start())
        : null;
    final data = result.data;
    Message? initialMessage;
    String? id;
    String title = data['title'] as String? ?? 'Conversation';
    String type = data['type'] as String? ?? 'group';
    if (result.type.toString() == 'room') {
      id = data['id'] as String?;
    } else if (result.type.toString() == 'person') {
      final personId = data['id'] as String?;
      final displayName = data['displayName'] as String?;
      final hasPerson = personId != null && displayName != null;
      logAppDebug(AppDebugEvent.personSearchLookup,
          hasPerson ? AppDebugOutcome.complete : AppDebugOutcome.unavailable,
          clock: personTap);
      if (!hasPerson) return;
      final resolution = personTap == null ? null : (Stopwatch()..start());
      try {
        final room = await api!.findDirectRoom(
          personId: personId,
          displayName: displayName,
        );
        logAppDebug(
            AppDebugEvent.personSearchDirectRoom,
            room == null
                ? AppDebugOutcome.unavailable
                : AppDebugOutcome.complete,
            clock: resolution);
        if (!mounted || !current()) {
          logAppDebug(AppDebugEvent.personSearchRoute, AppDebugOutcome.stale,
              clock: personTap);
          return;
        }
        if (room == null) {
          ScaffoldMessenger.of(context).showSnackBar(const SnackBar(
            content:
                Text('No existing direct conversation found for this person.'),
          ));
          return;
        }
        id = room['id'] as String?;
        title = displayName;
        type = 'direct';
      } catch (error) {
        logAppDebug(
            AppDebugEvent.personSearchDirectRoom, AppDebugOutcome.failed,
            clock: resolution);
        if (!mounted || !current()) return;
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(
              content: Text(error is ApiException
                  ? error.message
                  : 'Could not open this conversation. Try again.')),
        );
        return;
      }
    } else if (result.type == 'message') {
      id = data['roomId'] as String?;
      if (id == null) return;
      // This is a navigation token, not rendered message content. The page
      // fetches the authoritative target before displaying or acknowledging it.
      initialMessage = Message(
          id: data['id'] as String,
          roomId: id,
          roomType: data['roomType'] as String? ?? 'group');
      title = data['roomTitle'] as String? ?? 'Conversation';
      type = data['roomType'] as String? ?? 'group';
    }
    if (id == null || !current() || isRoomBlocked(id)) return;
    _navigate(0);
    _openRoom(
        Room(id: id, title: title, type: type, creatorId: '', created: ''),
        initialMessage: initialMessage);
    if (personTap != null) {
      logAppDebug(AppDebugEvent.personSearchRoute, AppDebugOutcome.submitted,
          clock: personTap);
    }
  }

  static String _personSearchTitle(Map<String, dynamic> data) {
    String namePart(String key) => switch (data[key]) {
          final String value => value.trim(),
          _ => '',
        };

    final displayName = namePart('displayName');
    if (displayName.isNotEmpty) return displayName;
    final name = [namePart('firstName'), namePart('lastName')]
        .where((part) => part.isNotEmpty)
        .join(' ');
    if (name.isNotEmpty) return name;
    final nickname = namePart('nickName');
    return nickname.isNotEmpty ? nickname : 'Unknown person';
  }

  Widget _inbox() {
    if (_sectionGeneration != currentAccountGeneration ||
        !identical(_sectionStore, accountPreferencesDatabase)) {
      _activitySection = null;
      _sectionGeneration = currentAccountGeneration;
      _sectionStore = accountPreferencesDatabase;
      _sectionId = null;
      _unreadOnly = false;
      _favoritesOnly = true;
    }
    final scheme = Theme.of(context).colorScheme;
    return ColoredBox(
      color: scheme.surfaceContainerLow,
      child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
        WorkspaceListHeader(
          title: 'Messages',
          refreshLabel: 'Refresh spaces',
          onRefresh: _refresh,
          actions: [
            IconButton(
                tooltip: 'Settings',
                onPressed: () =>
                    _openWorkspaceRoute(Constants().settingsPageRoute),
                icon: const Icon(Icons.settings_outlined)),
          ],
        ),
        Padding(
          padding: const EdgeInsets.symmetric(horizontal: 16),
          child: BlocConsumer<SearchBloc, SearchState>(
            listener: (context, state) {
              final query = switch (state) {
                SearchLoading() => state.query,
                SearchLoaded() => state.query,
                SearchError() => state.query,
                _ => '',
              };
              // Pagination can move focus into the menu. Keep its current
              // session open without reopening an already dismissed menu.
              if ((_searchFocusNode.hasFocus || _searchMenuController.isOpen) &&
                  query.isNotEmpty &&
                  query == _searchController.text.trim()) {
                if (!_searchMenuController.isOpen) {
                  _searchMenuController.open();
                }
              } else {
                _searchMenuController.close();
              }
            },
            builder: (context, state) => LayoutBuilder(
              builder: (context, constraints) => MenuAnchor(
                controller: _searchMenuController,
                childFocusNode: _searchFocusNode,
                crossAxisUnconstrained: false,
                style: MenuStyle(
                  padding: const WidgetStatePropertyAll(EdgeInsets.zero),
                  shape: WidgetStatePropertyAll(RoundedRectangleBorder(
                      borderRadius: BorderRadius.circular(10))),
                  side: WidgetStatePropertyAll(BorderSide(
                      color: Theme.of(context).colorScheme.outlineVariant)),
                  minimumSize:
                      WidgetStatePropertyAll(Size(constraints.maxWidth, 0)),
                  maximumSize:
                      WidgetStatePropertyAll(Size(constraints.maxWidth, 300)),
                ),
                menuChildren: [
                  if (state is SearchError)
                    const Padding(
                        padding: EdgeInsets.all(12),
                        child: Text('Search failed. Try a different search.')),
                  if (state case final SearchLoaded loaded)
                    Builder(builder: (context) {
                      final query = loaded.query;
                      final theme = Theme.of(context);
                      final colors = theme.colorScheme;
                      final results = loaded.results;
                      const rowHeight = 53.0;
                      final loading =
                          loaded.isRefreshing || loaded.isLoadingMore;
                      return SizedBox(
                        key: ValueKey('global-search-$query'),
                        width: constraints.maxWidth,
                        child: Column(
                          mainAxisSize: MainAxisSize.min,
                          crossAxisAlignment: CrossAxisAlignment.stretch,
                          children: [
                            if (results.isEmpty &&
                                !loading &&
                                !loaded.incomplete)
                              Padding(
                                padding:
                                    const EdgeInsets.fromLTRB(12, 10, 12, 0),
                                child: Column(
                                    crossAxisAlignment:
                                        CrossAxisAlignment.start,
                                    children: [
                                      Text(
                                        'No matches',
                                        style: theme.textTheme.bodyMedium
                                            ?.copyWith(
                                                fontWeight: FontWeight.w600),
                                      ),
                                      Text(
                                        'Try a different search.',
                                        style: theme.textTheme.bodySmall
                                            ?.copyWith(
                                                color: colors.onSurfaceVariant),
                                      ),
                                    ]),
                              ),
                            if (results.isNotEmpty)
                              SizedBox(
                                height: (results.length * rowHeight)
                                    .clamp(0, 159)
                                    .toDouble(),
                                child: NotificationListener<
                                    ScrollUpdateNotification>(
                                  onNotification: (notification) {
                                    if (loaded.hasLocalOverflow &&
                                        notification.metrics.extentAfter < 60) {
                                      context.read<SearchBloc>().add(
                                          const RevealMoreLocalSearchResults());
                                    }
                                    return false;
                                  },
                                  child: ListView.builder(
                                    primary: false,
                                    padding: EdgeInsets.zero,
                                    itemExtent: rowHeight,
                                    itemCount: results.length,
                                    itemBuilder: (context, index) {
                                      final result = results[index];
                                      final data = result.data;
                                      final message = result.type == 'message';
                                      final direct = data['type'] == 'direct';
                                      final person = result.type == 'person';
                                      final title = switch (result.type) {
                                        'message' =>
                                          '${data['roomTitle'] ?? 'Conversation'} · Message',
                                        'person' => _personSearchTitle(data),
                                        _ => (data['title'] ??
                                                data['displayName'] ??
                                                'Conversation')
                                            .toString(),
                                      };
                                      final detail = message
                                          ? MessageBody.plainText(
                                              text: data['text'] as String?,
                                              markdown:
                                                  data['markdown'] as String?,
                                              html: data['html'] as String?)
                                          : direct
                                              ? 'Direct message'
                                              : person
                                                  ? 'Person'
                                                  : 'Space';
                                      return MenuItemButton(
                                        leadingIcon: Container(
                                          width: 36,
                                          height: 36,
                                          decoration: BoxDecoration(
                                              color: colors.primaryContainer,
                                              borderRadius:
                                                  BorderRadius.circular(12)),
                                          child: Icon(
                                              message
                                                  ? Icons.message_outlined
                                                  : direct || person
                                                      ? Icons.person_outline
                                                      : Icons.group_outlined,
                                              color: colors.primary,
                                              size: 20),
                                        ),
                                        onPressed: () {
                                          _clearSearch();
                                          _openSearchResult(result);
                                        },
                                        child: Column(
                                          mainAxisAlignment:
                                              MainAxisAlignment.center,
                                          crossAxisAlignment:
                                              CrossAxisAlignment.start,
                                          children: [
                                            Text(title,
                                                maxLines: 1,
                                                overflow: TextOverflow.ellipsis,
                                                style: theme
                                                    .textTheme.bodyMedium
                                                    ?.copyWith(
                                                        fontWeight:
                                                            FontWeight.w600)),
                                            Text(detail,
                                                maxLines: 1,
                                                overflow: TextOverflow.ellipsis,
                                                style: theme.textTheme.bodySmall
                                                    ?.copyWith(
                                                        color: colors
                                                            .onSurfaceVariant)),
                                          ],
                                        ),
                                      );
                                    },
                                  ),
                                ),
                              ),
                            if (loading)
                              SizedBox(
                                height: 42,
                                child: Row(
                                  mainAxisAlignment: MainAxisAlignment.center,
                                  children: [
                                    const SizedBox.square(
                                      dimension: 16,
                                      child: CircularProgressIndicator(
                                          strokeWidth: 2),
                                    ),
                                    const SizedBox(width: 10),
                                    Flexible(
                                      child: Text(
                                        loaded.isLoadingMore
                                            ? 'Loading more…'
                                            : 'Searching…',
                                        maxLines: 1,
                                        overflow: TextOverflow.ellipsis,
                                      ),
                                    ),
                                  ],
                                ),
                              )
                            else ...[
                              if (loaded.incomplete)
                                const Padding(
                                  padding: EdgeInsets.fromLTRB(12, 10, 12, 0),
                                  child: Text('Couldn’t load more results.'),
                                ),
                              if (loaded.hasMore)
                                TextButton(
                                  onPressed: () => context
                                      .read<SearchBloc>()
                                      .add(const LoadMoreSearchResults()),
                                  child: Text(loaded.incomplete
                                      ? 'Try again'
                                      : 'Load more'),
                                ),
                            ],
                          ],
                        ),
                      );
                    }),
                ],
                child: Row(
                  children: [
                    Expanded(
                        child: SizedBox(
                      height: 50,
                      child: TextField(
                        controller: _searchController,
                        focusNode: _searchFocusNode,
                        textAlign: TextAlign.start,
                        textAlignVertical: TextAlignVertical.center,
                        style: Theme.of(context).textTheme.bodyMedium,
                        onChanged: (value) {
                          _searchMenuController.close();
                          context.read<SearchBloc>().add(PerformSearch(value,
                              beforeRequest: afterHistoryFrame));
                          setState(() => _unreadOnly = false);
                        },
                        onEditingComplete: () {
                          final query = _searchController.text.trim();
                          if (query.isNotEmpty) {
                            context.read<SearchBloc>().add(PerformSearch(query,
                                beforeRequest: afterHistoryFrame,
                                findExactRoom: true));
                          }
                        },
                        decoration: InputDecoration(
                          hintText: 'Find a space or person',
                          prefixIcon: const Icon(Icons.search, size: 20),
                          suffixIcon: _searchController.text.isEmpty
                              ? null
                              : IconButton(
                                  tooltip: 'Clear search',
                                  icon: const Icon(Icons.clear, size: 18),
                                  onPressed: _clearSearch,
                                ),
                          isDense: true,
                          contentPadding: const EdgeInsets.symmetric(
                              horizontal: 12, vertical: 14),
                          enabledBorder: OutlineInputBorder(
                            borderRadius: BorderRadius.circular(12),
                            borderSide:
                                BorderSide(color: scheme.outlineVariant),
                          ),
                        ),
                      ),
                    )),
                    const SizedBox(width: 4),
                    IconButton(
                      tooltip: 'Search filters',
                      isSelected:
                          state is SearchLoaded && !state.filters.isDefault,
                      icon: const Icon(Icons.filter_list),
                      selectedIcon:
                          Icon(Icons.filter_list, color: scheme.primary),
                      onPressed: _showSearchFilters,
                    ),
                  ],
                ),
              ),
            ),
          ),
        ),
        ListenableBuilder(
            listenable: accountPreferencesDatabase?.listenable() ??
                const AlwaysStoppedAnimation(0),
            builder: (context, _) {
              final store = ChatSections.capture();
              final pinned = store.pinned;
              final chips = <String, Widget>{
                'builtin:All': ChoiceChip(
                    label: const Text('All'),
                    showCheckmark: false,
                    selected: !_favoritesOnly &&
                        !_unreadOnly &&
                        !_focusedOnly &&
                        !_savedOnly &&
                        !_remindersOnly &&
                        _sectionId == null &&
                        _activitySection == null,
                    onSelected: (_) => _selectChatSection('builtin:All')),
                'builtin:Unread': ChoiceChip(
                    label: const Text('Unread'),
                    showCheckmark: false,
                    selected: _unreadOnly,
                    onSelected: (_) => _selectChatSection('builtin:Unread')),
                'builtin:Focused': ChoiceChip(
                    label: const Text('Focused'),
                    showCheckmark: false,
                    selected: _focusedOnly,
                    onSelected: (_) => _selectChatSection('builtin:Focused')),
                'builtin:Favorites': ChoiceChip(
                    label: const Text('Favorites'),
                    showCheckmark: false,
                    selected: _favoritesOnly,
                    onSelected: (_) => _selectChatSection('builtin:Favorites')),
                'builtin:Saved': ChoiceChip(
                    label: const Text('Saved'),
                    showCheckmark: false,
                    selected: _savedOnly,
                    onSelected: (_) => _selectChatSection('builtin:Saved')),
                'builtin:Reminders': ChoiceChip(
                    label: const Text('Reminders'),
                    showCheckmark: false,
                    selected: _remindersOnly,
                    onSelected: (_) => _selectChatSection('builtin:Reminders')),
                for (final name in ['Drafts', 'Mentions'])
                  'builtin:$name': ChoiceChip(
                    label: Text(name),
                    showCheckmark: false,
                    selected: _activitySection == 'builtin:$name',
                    onSelected: (_) => _selectChatSection('builtin:$name'),
                  ),
                for (final section in store.sections)
                  'custom:${section.id}': GestureDetector(
                      onLongPressStart: (details) =>
                          _sectionMenu(section, details.globalPosition),
                      onSecondaryTapUp: (details) =>
                          _sectionMenu(section, details.globalPosition),
                      child: ChoiceChip(
                          showCheckmark: false,
                          label: Text(
                              section.name.trim().toLowerCase() == 'unread'
                                  ? '${section.name} (custom)'
                                  : section.name),
                          selected: _sectionId == section.id,
                          onSelected: (_) =>
                              _selectChatSection('custom:${section.id}'))),
              };
              return Padding(
                padding: const EdgeInsets.fromLTRB(16, 12, 16, 8),
                child: Row(children: [
                  Expanded(
                    child: SingleChildScrollView(
                      scrollDirection: Axis.horizontal,
                      child: Row(spacing: 8, children: [
                        for (final id in store.order(chips.keys))
                          if (pinned.contains(id))
                            KeyedSubtree(
                              key: id == _selectedSectionId
                                  ? _selectedSectionKey
                                  : ValueKey(id),
                              child: chips[id]!,
                            ),
                        Tooltip(
                          message: 'Create section',
                          child: ActionChip(
                            label: const Icon(Icons.add, size: 18),
                            onPressed: _createSection,
                          ),
                        ),
                      ]),
                    ),
                  ),
                  IconButton(
                    tooltip: 'Manage sections',
                    icon: Stack(
                      clipBehavior: Clip.none,
                      children: [
                        const Icon(Icons.list_alt_outlined),
                        PositionedDirectional(
                          end: -3,
                          bottom: -2,
                          child: ColoredBox(
                            color: scheme.surface,
                            child:
                                const Icon(Icons.settings_outlined, size: 13),
                          ),
                        ),
                      ],
                    ),
                    onPressed: _manageSections,
                  ),
                ]),
              );
            }),
        Expanded(
            child: RoomsPage(
          key: const PageStorageKey('workspace-inbox'),
          selectedRoomId: _selectedRoom?.id,
          favoritesOnly: _favoritesOnly,
          unreadOnly: _unreadOnly,
          sectionId: _sectionId,
          focusedOnly: _focusedOnly,
          savedOnly: _savedOnly,
          remindersOnly: _remindersOnly,
          draftsOnly: _activitySection == "builtin:Drafts",
          mentionsOnly: _activitySection == "builtin:Mentions",
          onRoomOpened: _openRoom,
        )),
      ]),
    );
  }

  Widget _emptyConversation() => ColoredBox(
        color: Theme.of(context).colorScheme.surface,
        child: Center(
            child: Padding(
          padding: const EdgeInsets.all(28),
          child: Column(mainAxisSize: MainAxisSize.min, children: [
            Container(
              padding: const EdgeInsets.all(22),
              decoration: BoxDecoration(
                color: Theme.of(context).colorScheme.primaryContainer,
                borderRadius: BorderRadius.circular(24),
              ),
              child: Icon(Icons.forum_outlined,
                  size: 38, color: Theme.of(context).colorScheme.primary),
            ),
            const SizedBox(height: 22),
            Text('Select a conversation',
                style: Theme.of(context)
                    .textTheme
                    .titleLarge
                    ?.copyWith(fontWeight: FontWeight.w600)),
            const SizedBox(height: 8),
            Text('Choose a space or person to pick up where you left off.',
                textAlign: TextAlign.center,
                style: TextStyle(
                    color: Theme.of(context).colorScheme.onSurfaceVariant)),
          ]),
        )),
      );

  Widget _messages(bool split) =>
      LayoutBuilder(builder: (context, constraints) {
        return Stack(children: [
          Positioned(
              left: 0,
              top: 0,
              bottom: 0,
              width: split ? 320 : constraints.maxWidth,
              child: Offstage(
                  offstage: !split && _mobileConversation,
                  child: TickerMode(
                      enabled: split || !_mobileConversation,
                      child: _inbox()))),
          Positioned(
              left: split ? 320 : 0,
              top: 0,
              bottom: 0,
              right: 0,
              child: Offstage(
                  offstage: !split && !_mobileConversation,
                  child: TickerMode(
                      enabled: split || _mobileConversation,
                      child: DecoratedBox(
                        decoration: BoxDecoration(
                            border: split
                                ? Border(
                                    left: BorderSide(
                                        color: Theme.of(context)
                                            .colorScheme
                                            .outlineVariant))
                                : null),
                        child: _selectedRoom == null
                            ? _emptyConversation()
                            : _conversation(_selectedRoom!,
                                embedded: split,
                                active: _index == 0 &&
                                    (split || _mobileConversation)),
                      )))),
        ]);
      });

  @override
  Widget build(BuildContext context) =>
      LayoutBuilder(builder: (context, constraints) {
        final desktop = constraints.maxWidth >= 1100;
        final split = constraints.maxWidth >= 700;
        final scheme = Theme.of(context).colorScheme;
        final mobileChat = !split && _mobileConversation && _index == 0;
        return Focus(
            autofocus: true,
            onKeyEvent: _handleWorkspaceKey,
            child: PopScope(
                canPop: !mobileChat,
                onPopInvokedWithResult: (didPop, result) {
                  if (!didPop && mobileChat) {
                    _closeConversation();
                  }
                },
                child: Scaffold(
                  body: SafeArea(
                      child: Row(children: [
                    if (desktop) ...[
                      NavigationRail(
                        selectedIndex: _index,
                        onDestinationSelected: _navigate,
                        minWidth: 88,
                        labelType: NavigationRailLabelType.all,
                        leading: Padding(
                            padding: const EdgeInsets.only(top: 12, bottom: 24),
                            child: Semantics(
                                label: 'WebexLite',
                                child: Container(
                                  width: 38,
                                  height: 38,
                                  decoration: BoxDecoration(
                                      color: scheme.primary,
                                      borderRadius: BorderRadius.circular(13)),
                                  alignment: Alignment.center,
                                  child: Text('w',
                                      style: TextStyle(
                                          color: scheme.onPrimary,
                                          fontSize: 26,
                                          fontWeight: FontWeight.w700)),
                                ))),
                        trailing: Expanded(
                            child: Align(
                                alignment: Alignment.bottomCenter,
                                child: Padding(
                                    padding: const EdgeInsets.only(bottom: 20),
                                    child: IconButton(
                                        tooltip: 'Settings',
                                        onPressed: () => _openWorkspaceRoute(
                                            Constants().settingsPageRoute),
                                        icon: const Icon(
                                            Icons.settings_outlined))))),
                        destinations: const [
                          NavigationRailDestination(
                              icon: Icon(Icons.chat_bubble_outline_rounded),
                              selectedIcon: Icon(Icons.chat_bubble_rounded),
                              label: Text('Messages')),
                          NavigationRailDestination(
                              icon: Icon(Icons.call_outlined),
                              selectedIcon: Icon(Icons.call),
                              label: Text('Calls')),
                          NavigationRailDestination(
                              icon: Icon(Icons.calendar_month_outlined),
                              selectedIcon: Icon(Icons.calendar_month),
                              label: Text('Meetings')),
                          NavigationRailDestination(
                              icon: Icon(Icons.groups_outlined),
                              selectedIcon: Icon(Icons.groups),
                              label: Text('Teams')),
                          NavigationRailDestination(
                              icon: Icon(Icons.smart_toy_outlined),
                              label: Text('AI')),
                        ],
                      ),
                      const VerticalDivider(width: 1),
                    ],
                    Expanded(
                        key: const ValueKey('workspace'),
                        child: PageStorage(
                          bucket: _pageStorage,
                          child: IndexedStack(index: _index, children: [
                            if (_visited.contains(0))
                              _messages(split)
                            else
                              const SizedBox.shrink(),
                            if (_visited.contains(1))
                              _secondary(
                                  'Calls',
                                  CallsPage(
                                      visible: _index == 1,
                                      beforeRequest: () => _afterPagePaint(1),
                                      onGoToFirstPage: () => _navigate(0)))
                            else
                              const SizedBox.shrink(),
                            if (_visited.contains(2))
                              ColoredBox(
                                color: Theme.of(context)
                                    .colorScheme
                                    .surfaceContainerLow,
                                child: Column(children: [
                                  WorkspaceListHeader(
                                      title: 'Meetings',
                                      refreshLabel: 'Refresh meetings',
                                      onRefresh: _refresh),
                                  Expanded(
                                      child: MeetingsPage(
                                          visible: _index == 2,
                                          beforeRequest: () =>
                                              _afterPagePaint(2),
                                          onGoToFirstPage: () => _navigate(0))),
                                ]),
                              )
                            else
                              const SizedBox.shrink(),
                            if (_visited.contains(3))
                              _teamsTab(context)
                            else
                              const SizedBox.shrink(),
                            AiPage(wide: desktop),
                          ]),
                        )),
                  ])),
                  bottomNavigationBar: desktop || mobileChat
                      ? null
                      : NavigationBar(
                          selectedIndex: _index,
                          onDestinationSelected: _navigate,
                          destinations: [
                            const NavigationDestination(
                                icon: Icon(Icons.chat_bubble_outline_rounded),
                                selectedIcon: Icon(Icons.chat_bubble_rounded),
                                label: 'Messages'),
                            const NavigationDestination(
                                icon: Icon(Icons.call_outlined),
                                selectedIcon: Icon(Icons.call),
                                label: 'Calls'),
                            const NavigationDestination(
                                icon: Icon(Icons.calendar_month_outlined),
                                selectedIcon: Icon(Icons.calendar_month),
                                label: 'Meetings'),
                            const NavigationDestination(
                                icon: Icon(Icons.groups_outlined),
                                selectedIcon: Icon(Icons.groups),
                                label: 'Teams'),
                            NavigationDestination(
                                icon: const Icon(Icons.smart_toy_outlined),
                                selectedIcon: Icon(Icons.smart_toy_outlined,
                                    color: scheme.primary),
                                label: 'AI'),
                          ],
                        ),
                )));
      });

  Widget _teamsTab(BuildContext context) {
    final api = context.watch<WebexApis?>();
    return TeamsPage(
      key: ValueKey((api, currentAccountGeneration)),
      beforeRequest: () => _afterPagePaint(3),
      visible: _index == 3,
      cache: teamsHistory == null ? null : TeamsCache(teamsHistory!),
      reader: switch (api) {
        WebexTeamsReader reader => reader,
        _ => null,
      },
    );
  }

  Widget _secondary(String title, Widget child) => Column(children: [
        AppBar(title: Text(title), automaticallyImplyLeading: false, actions: [
          IconButton(
              tooltip: 'Refresh $title',
              onPressed: _refresh,
              icon: const Icon(Icons.refresh))
        ]),
        Expanded(child: child),
      ]);
}
