// Adapted on 2026-12-23 from Packer's lib/widgets/log_view.dart
// (GPLv3, a0fee955e4c9bf3dab3aa5dbde9e32eb2c32be0a).
// https://gitlab.com/hafijulali/packer

import 'dart:async';
import 'dart:convert';
import 'dart:math';

import 'package:flutter/foundation.dart';
import '../../core/theme/material_compat.dart';
import 'package:flutter/rendering.dart'
    show SelectedContent, SelectionStatus, ViewportOffset;
import 'package:packer/logging/file_logger.dart';
import 'package:logger/logger.dart' as lg;

class SelectableLogView extends StatefulWidget {
  final FileLogger fileLogger;

  const SelectableLogView({super.key, required this.fileLogger});

  @override
  State<SelectableLogView> createState() => _SelectableLogViewState();
}

class _SelectableLogViewState extends State<SelectableLogView> {
  final ScrollController _scrollController = ScrollController();
  final TextEditingController _searchController = TextEditingController();
  final List<String> _logLines = [];
  List<String> _filteredLogLines = [];
  StreamSubscription<String>? _logSubscription;
  final List<String> _logBuffer = [];
  bool _initialLogsLoaded = false;
  Timer? _logUpdateTimer;
  Timer? _searchDebounceTimer;
  final FocusNode _searchFocusNode = FocusNode();

  lg.Level _logLevel = lg.Level.debug;

  static const int _pageSize = 100;
  int _fileOffset = 0; // Index of the first loaded history line.
  bool _isLoadingMore = false;
  bool _hasMoreLogs = true;
  final _selectionDelegate = _LogSelectionDelegate();
  bool _hasSelection = false;
  final Set<int> _pressedPointers = {};

  bool get _isSelecting => _hasSelection || _pressedPointers.isNotEmpty;

  @override
  void initState() {
    super.initState();
    // The logger emits writes on every platform, including when its native log
    // file has not been created yet. File-system watches are not portable.
    _logSubscription = widget.fileLogger.onNewLogEntry.listen(_queueLogEntry);
    unawaited(_loadInitialLogs());
    _searchController.addListener(() {
      _searchDebounceTimer?.cancel();
      _searchDebounceTimer = Timer(const Duration(milliseconds: 300), () {
        if (mounted) setState(_filterLogs);
      });
    });

    _scrollController.addListener(_maybeLoadPreviousLogs);
    _selectionDelegate.addListener(_selectionChanged);
  }

  @override
  void dispose() {
    _logSubscription?.cancel();
    _logUpdateTimer?.cancel();
    _searchDebounceTimer?.cancel();
    _selectionDelegate.dispose();
    _scrollController.dispose();
    _searchController.dispose();
    _searchFocusNode.dispose();
    super.dispose();
  }

  void _filterLogs() {
    final query = _searchController.text.toLowerCase();
    lg.Level? currentLevel;
    _filteredLogLines = [];
    for (final line in _logLines) {
      final match = RegExp(r'^\[[^\]]+\]\s+\[([A-Za-z]+)\]').firstMatch(line);
      if (match != null) {
        currentLevel = null;
        for (final level in lg.Level.values) {
          if (level.name == match.group(1)!.toLowerCase()) {
            currentLevel = level;
            break;
          }
        }
      }
      // Continuation lines inherit their entry's severity.
      if ((currentLevel == null || currentLevel.index >= _logLevel.index) &&
          (query.isEmpty || line.toLowerCase().contains(query))) {
        _filteredLogLines.add(line);
      }
    }
  }

  void _queueLogEntry(String entry) {
    if (!mounted) return;
    _logBuffer.addAll(const LineSplitter().convert(entry));
    if (!_initialLogsLoaded || (_logUpdateTimer?.isActive ?? false)) return;
    // Batch rather than debounce: continuous writes must still be displayed.
    _logUpdateTimer = Timer(const Duration(milliseconds: 100), () {
      if (!mounted || _logBuffer.isEmpty) return;
      setState(() {
        _logLines.addAll(_logBuffer);
        _logBuffer.clear();
        _filterLogs();
      });
      _scrollToBottom(followLive: true);
    });
  }

  Future<void> _loadInitialLogs() async {
    List<String> allLines = [];
    try {
      await widget.fileLogger.ready;
      if (!mounted) return;
      if (kIsWeb) {
        allLines =
            widget.fileLogger.memoryLogs
                .expand(const LineSplitter().convert)
                .toList();
      } else {
        final logFile = widget.fileLogger.logFile;
        if (await logFile.exists()) allLines = await logFile.readAsLines();
      }
    } catch (error) {
      allLines = ['Unable to load logs: $error'];
    }
    if (!mounted) return;

    // A write delivered while reading history may already be in that snapshot.
    // Remove only the overlapping history suffix / pending-entry prefix.
    for (
      var count = min(allLines.length, _logBuffer.length);
      count > 0;
      count--
    ) {
      if (listEquals(
        allLines.sublist(allLines.length - count),
        _logBuffer.sublist(0, count),
      )) {
        _logBuffer.removeRange(0, count);
        break;
      }
    }
    setState(() {
      _fileOffset = kIsWeb ? 0 : max(0, allLines.length - _pageSize);
      _hasMoreLogs = _fileOffset > 0;
      _logLines.addAll(allLines.sublist(_fileOffset));
      _logLines.addAll(_logBuffer);
      _logBuffer.clear();
      _initialLogsLoaded = true;
      _filterLogs();
    });
    _scrollToBottom();
  }

  void _maybeLoadPreviousLogs() {
    if (!_scrollController.hasClients || _isSelecting) return;
    final position = _scrollController.position;
    if (position.pixels < position.maxScrollExtent * 0.1) {
      unawaited(_loadPreviousLogs());
    }
  }

  void _selectionChanged() {
    final wasSelecting = _isSelecting;
    _hasSelection =
        _selectionDelegate.value.status == SelectionStatus.uncollapsed;
    if (wasSelecting && !_isSelecting) {
      // Selection notifications can be emitted during layout.
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (mounted) _maybeLoadPreviousLogs();
      });
    }
  }

  void _releasePointer(PointerEvent event) {
    _pressedPointers.remove(event.pointer);
    _maybeLoadPreviousLogs();
  }

  Future<void> _loadPreviousLogs() async {
    if (!_initialLogsLoaded || _isLoadingMore || !_hasMoreLogs || kIsWeb) {
      return;
    }

    setState(() {
      _isLoadingMore = true;
    });

    try {
      final logFile = widget.fileLogger.logFile;
      if (!await logFile.exists()) {
        _hasMoreLogs = false;
        return;
      }
      final allLines = await logFile.readAsLines();
      if (!mounted || _isSelecting) return;
      _fileOffset = min(_fileOffset, allLines.length);
      final linesToLoad = min(_pageSize, _fileOffset);
      _logLines.insertAll(
        0,
        allLines.sublist(_fileOffset - linesToLoad, _fileOffset),
      );
      _fileOffset -= linesToLoad;
      _hasMoreLogs = _fileOffset > 0;
    } catch (_) {
      _hasMoreLogs = false;
    } finally {
      if (mounted) {
        setState(() {
          _isLoadingMore = false;
          _filterLogs();
        });
      }
    }
  }

  void _scrollToBottom({bool followLive = false}) {
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (mounted &&
          _scrollController.hasClients &&
          (!followLive || !_isSelecting)) {
        _scrollController.animateTo(
          _scrollController.position.maxScrollExtent,
          duration: const Duration(milliseconds: 300),
          curve: Curves.easeOut,
        );
      }
    });
  }

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      floatingActionButton: Column(
        mainAxisAlignment: MainAxisAlignment.end,
        children: [
          FloatingActionButton(
            heroTag: 'log_scroll_to_bottom_fab',
            onPressed: _scrollToBottom,
            child: const Icon(Icons.arrow_downward),
          ),
          const SizedBox(height: 10),
          FloatingActionButton.extended(
            heroTag: 'log_search_fab',
            onPressed: () {
              // Focus the search bar when the search FAB is pressed
              FocusScope.of(context).requestFocus(_searchFocusNode);
            },
            label: const Text('Search'),
            icon: const Icon(Icons.search),
          ),
        ],
      ),

      appBar: AppBar(
        title: TextField(
          controller: _searchController,
          focusNode: _searchFocusNode,
          decoration: const InputDecoration(
            hintText: 'Search Logs',
            border: InputBorder.none,
          ),
        ),
        actions: [
          DropdownButton<lg.Level>(
            value: _logLevel,
            items:
                lg.Level.values
                    .map(
                      (level) => DropdownMenuItem(
                        value: level,
                        child: Text(level.toString().split('.').last),
                      ),
                    )
                    .toList(),
            onChanged: (level) {
              if (level != null) {
                setState(() {
                  _logLevel = level;
                  _filterLogs();
                });
              }
            },
          ),
        ],
      ),
      body: SelectionArea(
        child: _LogListView(
          selectionDelegate: _selectionDelegate,
          onPointerDown: (event) => _pressedPointers.add(event.pointer),
          onPointerEnd: _releasePointer,
          controller: _scrollController,
          itemCount: _filteredLogLines.length,
          itemBuilder: (context, index) {
            final logLine = _filteredLogLines[index];
            final searchQuery = _searchController.text.toLowerCase();

            if (searchQuery.isEmpty) {
              // An empty paragraph does not register for selection. Give a
              // blank log row a selectable line break without growing it.
              return Text(
                logLine.isEmpty ? '\n' : logLine,
                maxLines: logLine.isEmpty ? 1 : null,
                style: const TextStyle(fontFamily: 'monospace', fontSize: 12.0),
              );
            } else {
              final spans = <TextSpan>[];
              int start = 0;
              int indexOfHighlight;
              while ((indexOfHighlight = logLine.toLowerCase().indexOf(
                    searchQuery,
                    start,
                  )) !=
                  -1) {
                if (indexOfHighlight > start) {
                  spans.add(
                    TextSpan(text: logLine.substring(start, indexOfHighlight)),
                  );
                }
                spans.add(
                  TextSpan(
                    text: logLine.substring(
                      indexOfHighlight,
                      indexOfHighlight + searchQuery.length,
                    ),
                    style: const TextStyle(
                      backgroundColor: Colors.yellow,
                      color: Colors.black,
                    ),
                  ),
                );
                start = indexOfHighlight + searchQuery.length;
              }
              if (start < logLine.length) {
                spans.add(TextSpan(text: logLine.substring(start)));
              }
              return Text.rich(
                TextSpan(
                  children: spans,
                  style: const TextStyle(
                    fontFamily: 'monospace',
                    fontSize: 12.0,
                  ),
                ),
              );
            }
          },
        ),
      ),
    );
  }
}

class _LogListView extends ListView {
  _LogListView({
    required this.selectionDelegate,
    required this.onPointerDown,
    required this.onPointerEnd,
    required ScrollController controller,
    required int itemCount,
    required IndexedWidgetBuilder itemBuilder,
  }) : super.builder(
         controller: controller,
         itemCount: itemCount,
         itemBuilder: itemBuilder,
       );

  final _LogSelectionDelegate selectionDelegate;
  final ValueChanged<PointerDownEvent> onPointerDown;
  final ValueChanged<PointerEvent> onPointerEnd;

  @override
  Widget buildViewport(
    BuildContext context,
    ViewportOffset offset,
    AxisDirection axisDirection,
    List<Widget> slivers,
  ) {
    // The scrollable still owns edge scrolling. Register rows below its
    // viewport wrapper so only this delegate joins their clipboard text.
    return Listener(
      onPointerDown: onPointerDown,
      onPointerUp: onPointerEnd,
      onPointerCancel: onPointerEnd,
      child: SelectionContainer(
        delegate: selectionDelegate,
        child: super.buildViewport(context, offset, axisDirection, slivers),
      ),
    );
  }
}

class _LogSelectionDelegate extends StaticSelectionContainerDelegate {
  @override
  SelectedContent? getSelectedContent() {
    final lines = [
      for (final selectable in selectables)
        if (selectable.getSelectedContent() case final SelectedContent content)
          content.plainText == '\n' ? '' : content.plainText,
    ];
    return lines.isEmpty ? null : SelectedContent(plainText: lines.join('\n'));
  }
}
