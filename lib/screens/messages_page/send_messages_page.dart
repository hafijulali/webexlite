import '../../core/theme/material_compat.dart';
import 'widgets/message_composer.dart';

/// Kept for callers using the existing standalone send route.
class SendMessagesPage extends StatelessWidget {
  final String roomId;
  const SendMessagesPage({super.key, required this.roomId});
  @override
  Widget build(BuildContext context) => Scaffold(
        appBar: AppBar(title: const Text('New message')),
        body: Column(children: [
          const Expanded(
              child:
                  Center(child: Text('Write a message to this conversation.'))),
          MessageComposer(roomId: roomId),
        ]),
      );
}
