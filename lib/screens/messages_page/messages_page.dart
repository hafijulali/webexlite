import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_bloc/flutter_bloc.dart';
import 'package:packer/widgets/wdigets.dart';
import 'package:webexapis/routes/messages/model.dart';
import 'package:webexlite/custom/widgets/overlay.dart';
import 'package:webexlite/custom/widgets/app_bar.dart';

import '../../core/constants/constants.dart';
import 'package:packer/navigation/navigate.dart';
import 'bloc/messages_bloc.dart';
import 'bloc/messages_event.dart';
import 'bloc/messages_state.dart';
import 'send_messages_page.dart';

import 'package:webexapis/routes/people/model.dart';
import 'package:webexapis/webexapis.dart';
import '../../init.dart';
import 'package:packer/notifications/models.dart';

String _formatDateTime(DateTime dateTime) {
  final year = dateTime.year;
  final month = dateTime.month.toString().padLeft(2, '0');
  final day = dateTime.day.toString().padLeft(2, '0');
  final hour = dateTime.hour.toString().padLeft(2, '0');
  final minute = dateTime.minute.toString().padLeft(2, '0');

  return '$year-$month-$day $hour:$minute';
}

class MessagesPage extends StatefulWidget {
  final String roomId;
  final String roomTitle;
  final String roomType;

  const MessagesPage({
    required this.roomId,
    required this.roomTitle,
    required this.roomType,
    super.key,
  });

  @override
  State<MessagesPage> createState() => _MessagesPageState();
}

class _MessagesPageState extends State<MessagesPage> {
  final TextEditingController _searchController = TextEditingController();

  Future<String> _getPersonDisplayName(String? personEmail) async {
    logger?.debug('_getPersonDisplayName called for email: $personEmail',
        source: 'MessagesPage');
    if (personEmail == null || personEmail.isEmpty) {
      return "Unknown";
    }

    if (peopleDatabase != null && peopleDatabase!.containsKey(personEmail)) {
      final cachedPersonJson = peopleDatabase!.get(personEmail);
      if (cachedPersonJson != null) {
        final cachedPerson =
            Person.fromJson(Map<String, dynamic>.from(cachedPersonJson));
        logger?.debug('Person found in cache: ${cachedPerson.displayName}',
            source: 'MessagesPage');
        return cachedPerson.displayName ?? personEmail;
      }
    }

    try {
      final webexApis = context.read<WebexApis>();
      final response = await webexApis.getPeople(email: personEmail);
      logger?.debug('getPeople API response for $personEmail: $response',
          source: 'MessagesPage');
      if (response['items'] != null && (response['items'] as List).isNotEmpty) {
        final person = Person.fromJson(response['items'][0]);

        await peopleDatabase?.put(personEmail, person.toJson());
        logger?.debug(
            'Person fetched from API and cached: ${person.displayName}',
            source: 'MessagesPage');
        return person.displayName ?? personEmail;
      }
    } catch (e) {
      logger?.error('Error fetching person details for $personEmail: $e',
          source: 'MessagesPage');
    }
    return personEmail;
  }

  @override
  void initState() {
    super.initState();
    if (widget.roomId.isNotEmpty) {
      context.read<MessagesBloc>().add(LoadMessages(widget.roomId));
      currentRoomId = widget.roomId;
      currentRoomTitle = widget.roomTitle;
      currentRoomType = widget.roomType;
    }
  }

  @override
  void dispose() {
    currentRoomId = null;
    currentRoomTitle = null;
    currentRoomType = null;
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    Constants().currentPageRoute =
        "${Constants().messagesPageRoute} ${widget.roomTitle}";

    logger?.debug(
        "Building room: ${widget.roomTitle} roomType: ${widget.roomType} roomId: ${widget.roomId}",
        source: 'MessagesPage');

    return Builder(builder: (context) {
      return Scaffold(
        appBar: appBar(
          context,
          hintText: widget.roomTitle,
          searchController: _searchController,
          onRefresh: () {
            if (widget.roomId.isNotEmpty) {
              context
                  .read<MessagesBloc>()
                  .add(LoadMessages(widget.roomId, forceRefresh: true));
            }
          },
          onSearchEditingComplete: () {
            final query = _searchController.text;
            if (query.isNotEmpty) {
              context
                  .read<MessagesBloc>()
                  .add(SearchMessages(roomId: widget.roomId, query: query));
            }
          },
          roomId: widget.roomId,
          roomTitle: widget.roomTitle,
          roomType: widget.roomType,
        ),
        floatingActionButton: Column(
          mainAxisAlignment: MainAxisAlignment.end,
          children: [
            FloatingActionButton(
              heroTag: 'test_notification_fab', // Unique tag
              onPressed: () {
                notificationService?.showNotification(
                  LocalNotification(
                    id: 0,
                    title: 'New Message from ${widget.roomTitle}',
                    body: 'You have a new message in ${widget.roomTitle}.',
                    payload: 'new_message_from_${widget.roomId}',
                  ),
                );
                logger?.debug('Test notification sent', source: 'MessagesPage');
              },
              child: const Icon(Icons.notifications),
            ),
            const SizedBox(height: 16),
            FloatingActionButton(
              heroTag: 'message_fab_${widget.roomId}', // Unique tag
              onPressed: () {
                final useOverlay = settingsDatabase
                        ?.get(Constants().messageOverlaySettingsKey) ??
                    false;
                if (useOverlay) {
                  openSendMessagesOverlay(context, widget.roomId);
                } else {
                  Navigator.push(
                      context,
                      MaterialPageRoute(
                          builder: (context) =>
                              SendMessagesPage(roomId: widget.roomId)));
                }
              },
              child: const Icon(Icons.message),
            ),
          ],
        ),
        body: BlocBuilder<MessagesBloc, MessagesState>(
          builder: (context, state) {
            if (state is MessagesLoading || state is MessagesInitial) {
              return Center(
                child: Card(
                  margin: const EdgeInsets.all(32),
                  child: Padding(
                    padding: const EdgeInsets.all(32),
                    child: Column(
                      mainAxisSize: MainAxisSize.min,
                      children: [
                        const SizedBox(
                          width: 30,
                          height: 30,
                          child: CircularProgressIndicator(),
                        ),
                        const SizedBox(height: 16),
                        Text(
                          'Loading messages...',
                          style: Theme.of(context).textTheme.bodyMedium,
                        ),
                      ],
                    ),
                  ),
                ),
              );
            } else if (state is MessagesSearching) {
              return Center(
                child: Card(
                  margin: const EdgeInsets.all(32),
                  child: Padding(
                    padding: const EdgeInsets.all(32),
                    child: Column(
                      mainAxisSize: MainAxisSize.min,
                      children: [
                        const SizedBox(
                          width: 30,
                          height: 30,
                          child: CircularProgressIndicator(),
                        ),
                        const SizedBox(height: 16),
                        Text(
                          'Searching messages...',
                          style: Theme.of(context).textTheme.bodyMedium,
                        ),
                      ],
                    ),
                  ),
                ),
              );
            } else if (state is MessagesError) {
              return Center(
                child: Card(
                  margin: const EdgeInsets.all(32),
                  child: Padding(
                    padding: const EdgeInsets.all(24),
                    child: Column(
                      mainAxisSize: MainAxisSize.min,
                      children: [
                        Container(
                          padding: const EdgeInsets.all(12),
                          decoration: BoxDecoration(
                            color: Colors.red.withOpacity(0.1),
                            borderRadius: BorderRadius.circular(12),
                          ),
                          child: const Icon(
                            Icons.error_outline,
                            color: Colors.red,
                            size: 32,
                          ),
                        ),
                        const SizedBox(height: 16),
                        Text(
                          'Error Loading Messages',
                          style:
                              Theme.of(context).textTheme.titleMedium?.copyWith(
                                    fontWeight: FontWeight.w600,
                                  ),
                        ),
                        const SizedBox(height: 8),
                        Text(
                          state.error,
                          style:
                              Theme.of(context).textTheme.bodyMedium?.copyWith(
                                    color: Theme.of(context)
                                        .colorScheme
                                        .onSurface
                                        .withOpacity(0.7),
                                  ),
                          textAlign: TextAlign.center,
                        ),
                        const SizedBox(height: 16),
                        ElevatedButton.icon(
                          onPressed: () {
                            context.read<MessagesBloc>().add(
                                  LoadMessages(widget.roomId,
                                      forceRefresh: true),
                                );
                          },
                          icon: const Icon(Icons.refresh),
                          label: const Text('Retry'),
                        ),
                      ],
                    ),
                  ),
                ),
              );
            } else if (state is MessagesLoaded) {
              if (state.messages.isEmpty) {
                return Center(
                  child: Card(
                    margin: const EdgeInsets.all(32),
                    child: InkWell(
                      onTap: () => safePop(context),
                      borderRadius: BorderRadius.circular(12),
                      child: Padding(
                        padding: const EdgeInsets.all(32),
                        child: Column(
                          mainAxisSize: MainAxisSize.min,
                          children: [
                            Container(
                              padding: const EdgeInsets.all(8),
                              decoration: BoxDecoration(
                                color: Theme.of(context)
                                    .colorScheme
                                    .primary
                                    .withOpacity(0.1),
                                borderRadius: BorderRadius.circular(12),
                              ),
                              child: Icon(
                                Icons.inbox,
                                color: Theme.of(context).colorScheme.primary,
                                size: 32,
                              ),
                            ),
                            const SizedBox(height: 16),
                            Text(
                              'No Messages',
                              style: Theme.of(context)
                                  .textTheme
                                  .titleMedium
                                  ?.copyWith(
                                    fontWeight: FontWeight.w600,
                                  ),
                            ),
                            const SizedBox(height: 8),
                            Text(
                              'No messages found in this conversation.\nTap here to go back.',
                              style: Theme.of(context)
                                  .textTheme
                                  .bodyMedium
                                  ?.copyWith(
                                    color: Theme.of(context)
                                        .colorScheme
                                        .onSurface
                                        .withOpacity(0.7),
                                  ),
                              textAlign: TextAlign.center,
                            ),
                          ],
                        ),
                      ),
                    ),
                  ),
                );
              }
              logger?.debug('messages loaded: ${state.messages.length}',
                  source: 'MessagesPage');

              return PackerCardList<Message>(
                items: state.messages,
                itemBuilder: (message) => const SizedBox.shrink(),
                expandable: true,
                hasMore: state.hasMore,
                isLoadingMore: state.isLoadingMore,
                onLoadMore: () {
                  context.read<MessagesBloc>().add(const LoadMoreMessages());
                },
                cardPadding: EdgeInsets.zero,
                onLongPressWithDetails: (message, details) {
                  final isOwnMessage = message.personEmail == currentUserEmail;

                  showContextMenu(
                    context,
                    items: [
                      ContextMenuItem(
                        icon: Icons.copy,
                        label: 'Copy',
                        onTap: () async {
                          final messageText = message.text ?? "";
                          await Clipboard.setData(
                              ClipboardData(text: messageText));
                          showSnackbar('Copied to clipboard');
                        },
                      ),
                      if (isOwnMessage) ...[
                        ContextMenuItem(
                          icon: Icons.edit,
                          label: 'Edit',
                          onTap: () {
                            showSnackbar('Edit message - coming soon');
                          },
                        ),
                        ContextMenuItem(
                          icon: Icons.forward,
                          label: 'Forward',
                          onTap: () {
                            showSnackbar('Forward message - coming soon');
                          },
                        ),
                        ContextMenuItem(
                          icon: Icons.delete_outline,
                          label: 'Delete',
                          iconColor: Colors.red,
                          labelColor: Colors.red,
                          onTap: () {
                            context
                                .read<MessagesBloc>()
                                .add(DeleteMessage(message.id));
                            showSnackbar('Message deleted');
                          },
                        ),
                      ],
                    ],
                    details: details,
                  );
                },
                expansionItemBuilder: (message, isExpanded) {
                  return _MessageCard(
                    message: message,
                    isExpanded: isExpanded,
                    onShowImages: () {
                      final files = message.files;
                      if (files != null && files.isNotEmpty) {
                        showImages(context, files, initialIndex: 0);
                      }
                    },
                    getPersonDisplayName: _getPersonDisplayName,
                  );
                },
              );
            }
            return Container(); // Should not happen
          },
        ),
      );
    });
  }
}

void showImages(BuildContext context, List<String> urls,
    {int initialIndex = 0}) {
  openOverlay(context, urls, initialIndex: initialIndex);
}

class _MessageCard extends StatelessWidget {
  final Message message;
  final bool isExpanded;
  final VoidCallback? onLongPress;
  final VoidCallback? onShowImages;
  final Future<String> Function(String?) getPersonDisplayName;

  const _MessageCard({
    required this.message,
    this.isExpanded = false,
    this.onLongPress,
    this.onShowImages,
    required this.getPersonDisplayName,
  });

  @override
  Widget build(BuildContext context) {
    final messageText = message.text ?? "";
    final files = message.files;
    final hasFiles = files != null && files.isNotEmpty;
    final bodyText =
        messageText.isEmpty && hasFiles ? files.join(" ") : messageText;

    return InkWell(
      onLongPress: onLongPress,
      borderRadius: BorderRadius.circular(12),
      child: Padding(
        padding: const EdgeInsets.all(8),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Row(
              children: [
                Container(
                  padding: const EdgeInsets.all(8),
                  decoration: BoxDecoration(
                    color:
                        Theme.of(context).colorScheme.primary.withOpacity(0.1),
                    borderRadius: BorderRadius.circular(8),
                  ),
                  child: Icon(
                    hasFiles ? Icons.attach_file : Icons.message,
                    color: Theme.of(context).colorScheme.primary,
                    size: 20,
                  ),
                ),
                const SizedBox(width: 12),
                Expanded(
                  child: FutureBuilder<String>(
                    future: getPersonDisplayName(message.personEmail),
                    builder: (context, snapshot) {
                      final displayName =
                          snapshot.data ?? message.personEmail ?? 'Unknown';
                      return Column(
                        crossAxisAlignment: CrossAxisAlignment.start,
                        children: [
                          Text(
                            displayName,
                            style: Theme.of(context)
                                .textTheme
                                .titleMedium
                                ?.copyWith(
                                  fontWeight: FontWeight.w600,
                                ),
                          ),
                          Text(
                            _formatDateTime(
                                message.created?.toLocal() ?? DateTime.now()),
                            style:
                                Theme.of(context).textTheme.bodySmall?.copyWith(
                                      color: Theme.of(context)
                                          .colorScheme
                                          .onSurface
                                          .withOpacity(0.6),
                                    ),
                          ),
                        ],
                      );
                    },
                  ),
                ),
                if (hasFiles)
                  GestureDetector(
                    onTap: onShowImages,
                    child: Container(
                      padding: const EdgeInsets.symmetric(
                          horizontal: 8, vertical: 4),
                      decoration: BoxDecoration(
                        color: Theme.of(context).colorScheme.secondaryContainer,
                        borderRadius: BorderRadius.circular(12),
                      ),
                      child: Row(
                        mainAxisSize: MainAxisSize.min,
                        children: [
                          Icon(
                            Icons.image,
                            size: 14,
                            color: Theme.of(context)
                                .colorScheme
                                .onSecondaryContainer,
                          ),
                          const SizedBox(width: 4),
                          Text(
                            '${files.length}',
                            style: Theme.of(context)
                                .textTheme
                                .labelSmall
                                ?.copyWith(
                                  color: Theme.of(context)
                                      .colorScheme
                                      .onSecondaryContainer,
                                  fontWeight: FontWeight.w600,
                                ),
                          ),
                        ],
                      ),
                    ),
                  ),
              ],
            ),
            if (bodyText.isNotEmpty) ...[
              const SizedBox(height: 12),
              Text(
                bodyText,
                style: Theme.of(context).textTheme.bodyMedium,
                maxLines: isExpanded ? null : 4,
                overflow: isExpanded ? null : TextOverflow.ellipsis,
              ),
            ],
            if (hasFiles) ...[
              const SizedBox(height: 8),
              Wrap(
                spacing: 4,
                runSpacing: 4,
                children: files.take(3).map((file) {
                  final fileName = file.split('/').last;
                  final displayName =
                      fileName.contains('webexapis.com') ? 'Image' : fileName;
                  return Container(
                    padding:
                        const EdgeInsets.symmetric(horizontal: 8, vertical: 4),
                    decoration: BoxDecoration(
                      color:
                          Theme.of(context).colorScheme.surfaceContainerHighest,
                      borderRadius: BorderRadius.circular(8),
                    ),
                    child: Row(
                      mainAxisSize: MainAxisSize.min,
                      children: [
                        Icon(
                          Icons.insert_drive_file,
                          size: 14,
                          color: Theme.of(context).colorScheme.onSurfaceVariant,
                        ),
                        const SizedBox(width: 4),
                        Flexible(
                          child: Text(
                            displayName,
                            style: Theme.of(context)
                                .textTheme
                                .labelSmall
                                ?.copyWith(
                                  color: Theme.of(context)
                                      .colorScheme
                                      .onSurfaceVariant,
                                ),
                            overflow: TextOverflow.ellipsis,
                            maxLines: 1,
                          ),
                        ),
                      ],
                    ),
                  );
                }).toList(),
              ),
            ],
          ],
        ),
      ),
    );
  }
}
