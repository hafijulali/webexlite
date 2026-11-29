import 'package:flutter/material.dart';
import '../../../core/services/room_participants.dart';

class ParticipantPicker extends StatefulWidget {
  final List<RoomParticipant> people;
  final int selected;
  final bool loading;
  final bool failed;
  final ValueChanged<RoomParticipant> onPick;
  final VoidCallback onRetry;
  const ParticipantPicker(
      {super.key,
      required this.people,
      required this.selected,
      required this.loading,
      required this.failed,
      required this.onPick,
      required this.onRetry});

  @override
  State<ParticipantPicker> createState() => _ParticipantPickerState();
}

class _ParticipantPickerState extends State<ParticipantPicker> {
  final _scroll = ScrollController();
  final _rows = <String, GlobalKey>{};

  @override
  void didUpdateWidget(covariant ParticipantPicker oldWidget) {
    super.didUpdateWidget(oldWidget);
    final ids = widget.people.map((person) => person.personId).toSet();
    _rows.removeWhere((id, _) => !ids.contains(id));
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
          child: widget.loading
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
              : widget.failed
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
                      : SingleChildScrollView(
                          controller: _scroll,
                          // At most 50 suggestions are built. Actual row geometry
                          // handles both missing emails and enlarged font sizes.
                          child:
                              Column(mainAxisSize: MainAxisSize.min, children: [
                            for (var index = 0;
                                index < widget.people.length;
                                index++)
                              _row(context, index),
                          ]),
                        ),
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
