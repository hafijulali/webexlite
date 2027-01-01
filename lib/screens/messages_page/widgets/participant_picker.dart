import '../../../core/theme/material_compat.dart';
import 'package:flutter/rendering.dart' show ScrollDirection;
import '../../../core/services/room_participants.dart';

class ParticipantPicker extends StatefulWidget {
  final List<RoomParticipant> people;
  final int selected;
  final bool loading;
  final bool failed;
  final ValueChanged<RoomParticipant> onPick;
  final VoidCallback onRetry;
  final VoidCallback? onNearEnd;
  const ParticipantPicker(
      {super.key,
      required this.people,
      required this.selected,
      required this.loading,
      required this.failed,
      required this.onPick,
      required this.onRetry,
      this.onNearEnd});

  @override
  State<ParticipantPicker> createState() => _ParticipantPickerState();
}

class _ParticipantPickerState extends State<ParticipantPicker> {
  final _scroll = ScrollController();
  final _rows = <String, GlobalKey>{};
  bool _userScrolling = false;

  @override
  void didUpdateWidget(covariant ParticipantPicker oldWidget) {
    super.didUpdateWidget(oldWidget);
    final ids = widget.people.map((person) => person.personId).toSet();
    _rows.removeWhere((id, _) => !ids.contains(id));
    if (oldWidget.selected == widget.selected) return;
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!mounted || widget.people.isEmpty) return;
      final index = widget.selected.clamp(0, widget.people.length - 1).toInt();
      final target = _rows[widget.people[index].personId]?.currentContext;
      if (target != null) Scrollable.ensureVisible(target, alignment: .5);
    });
  }

  @override
  void dispose() {
    _scroll.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final media = MediaQuery.of(context);
    final height = ((media.size.height - media.viewInsets.bottom) * .25)
        .clamp(48.0, 180.0);
    return Padding(
      padding: const EdgeInsets.only(bottom: 8),
      child: Material(
        key: const ValueKey('participant-picker'),
        color: Theme.of(context).colorScheme.surfaceContainerHigh,
        borderRadius: BorderRadius.circular(12),
        clipBehavior: Clip.antiAlias,
        child: ConstrainedBox(
          constraints: BoxConstraints(maxHeight: height),
          child: widget.loading && widget.people.isEmpty
              ? const Padding(
                  padding: EdgeInsets.all(12),
                  child: Row(children: [
                    SizedBox(
                        width: 16,
                        height: 16,
                        child: CircularProgressIndicator(strokeWidth: 2)),
                    SizedBox(width: 10),
                    Expanded(child: Text('Loading participants…'))
                  ]))
              : widget.failed && widget.people.isEmpty
                  ? SingleChildScrollView(
                      child: Padding(
                          padding: const EdgeInsets.symmetric(horizontal: 12),
                          child: Wrap(
                              crossAxisAlignment: WrapCrossAlignment.center,
                              children: [
                                const Text('Participants unavailable.'),
                                TextButton(
                                    onPressed: widget.onRetry,
                                    child: const Text('Retry participants')),
                              ])))
                  : widget.people.isEmpty
                      ? const Padding(
                          padding: EdgeInsets.all(12),
                          child: Text('No matching participants'))
                      : NotificationListener<ScrollNotification>(
                          onNotification: (notification) {
                            if (notification is UserScrollNotification) {
                              _userScrolling = notification.direction !=
                                  ScrollDirection.idle;
                            }
                            if (notification is ScrollUpdateNotification &&
                                (notification.dragDetails != null ||
                                    _userScrolling) &&
                                notification.metrics.extentAfter < 100) {
                              widget.onNearEnd?.call();
                            }
                            if (notification is ScrollEndNotification) {
                              _userScrolling = false;
                            }
                            return false;
                          },
                          child: SingleChildScrollView(
                            controller: _scroll,
                            // Buffered suggestions expand on user scroll. Row geometry
                            // handles both missing emails and enlarged font sizes.
                            child: Column(
                                mainAxisSize: MainAxisSize.min,
                                children: [
                                  if (widget.failed)
                                    TextButton(
                                        onPressed: widget.onRetry,
                                        child:
                                            const Text('Retry participants')),
                                  for (var index = 0;
                                      index < widget.people.length;
                                      index++)
                                    _row(context, index),
                                ]),
                          )),
        ),
      ),
    );
  }

  Widget _row(BuildContext context, int index) {
    final person = widget.people[index];
    return Semantics(
      key: _rows.putIfAbsent(person.personId, GlobalKey.new),
      selected: index == widget.selected,
      button: true,
      child: ListTile(
        key: ValueKey('mention-person-${person.personId}'),
        selected: index == widget.selected,
        selectedTileColor: Theme.of(context).colorScheme.secondaryContainer,
        title: Text(person.name, maxLines: 1, overflow: TextOverflow.ellipsis),
        subtitle: person.email.isEmpty
            ? null
            : Text(person.email, maxLines: 1, overflow: TextOverflow.ellipsis),
        onTap: () => widget.onPick(person),
      ),
    );
  }
}
