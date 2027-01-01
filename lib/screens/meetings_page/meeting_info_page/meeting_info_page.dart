import 'dart:async';

import '../../../core/services/history_snapshot_pages.dart';
import '../../../core/services/meeting_notifications.dart';
import '../../../core/theme/material_compat.dart';
import 'package:flutter/services.dart';
import 'package:packer/utils/date_time_utils.dart';
import 'package:packer/widgets/app_bar.dart';
import 'package:url_launcher/url_launcher_string.dart';
import 'package:webexapis/routes/meetings/model.dart';
import 'package:webexapis/webexapis.dart';
import 'package:provider/provider.dart';

import '../../../init.dart';

class MeetingInfoPage extends StatefulWidget {
  final String meetingId;

  const MeetingInfoPage({super.key, required this.meetingId});

  @override
  State<MeetingInfoPage> createState() => _MeetingInfoPageState();
}

class _MeetingInfoPageState extends State<MeetingInfoPage> {
  Meeting? _meeting;
  MeetingStatus? _status;
  bool _isLoading = true;
  String? _error;

  @override
  void initState() {
    super.initState();
    _loadMeetingDetails();
  }

  Future<void> _loadMeetingDetails() async {
    setState(() {
      _isLoading = _meeting == null;
      _error = null;
    });
    final webexApis = context.read<WebexApis>();
    final cache = meetingsHistory;
    final generation = currentAccountGeneration;
    bool current() =>
        mounted &&
        generation == currentAccountGeneration &&
        identical(webexApis, context.read<WebexApis>()) &&
        !databaseRestoreInProgress.value &&
        !databaseRestoreNeedsRecovery;
    // First try to load from cache
    try {
      final cachedMeeting = await cache?.read('meeting_${widget.meetingId}');
      if (!current()) return;
      if (cachedMeeting != null) {
        final row = Map<String, dynamic>.from(cachedMeeting);
        setState(() {
          _meeting = Meeting.fromJson(row);
          _status = MeetingStatus.fromWebex(row);
          _isLoading = false;
        });
      }
    } catch (_) {
      logger?.debug('Could not read cached meeting', source: 'MeetingInfoPage');
    }

    // Paint the selected meeting or its loading state before refreshing it.
    if (!current()) return;
    await afterHistoryFrame();
    if (!current()) return;
    try {
      final response = await webexApis.getMeeting(widget.meetingId);
      if (!current()) return;
      if (response['id'] == widget.meetingId) {
        final meeting = Meeting.fromJson(response);
        unawaited(meetingNotifications.fetched(webexApis, [response]));
        // Cache the meeting details
        try {
          await cache?.putAll({'meeting_${widget.meetingId}': response});
        } catch (_) {
          // Local history can be unavailable independently of meeting details.
        }
        if (!current()) return;
        setState(() {
          _meeting = meeting;
          _status = MeetingStatus.fromWebex(response);
          _isLoading = false;
        });
      } else {
        throw const FormatException('Missing meeting details');
      }
    } catch (_) {
      if (!current()) return;
      // If we had cached data, show it with error indicator
      if (_meeting != null) {
        setState(() {
          _isLoading = false;
        });
        logger?.warn('Failed to refresh meeting, showing cached details',
            source: 'MeetingInfoPage');
      } else {
        setState(() {
          _error = 'Could not load meeting details.';
          _isLoading = false;
        });
      }
    }
  }

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      appBar: PackerAppBar(
        leading: const BackButton(),
        actions: const [],
        center: const Text('Meeting Details'),
      ),
      body: _buildBody(),
    );
  }

  Widget _buildBody() {
    if (_isLoading) {
      return const Center(child: CircularProgressIndicator());
    }

    if (_error != null) {
      return Center(
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            const Icon(Icons.error_outline, size: 48, color: Colors.red),
            const SizedBox(height: 16),
            Text('Error: $_error'),
            const SizedBox(height: 16),
            ElevatedButton.icon(
              onPressed: _loadMeetingDetails,
              icon: const Icon(Icons.refresh),
              label: const Text('Retry'),
            ),
          ],
        ),
      );
    }

    if (_meeting == null) {
      return const Center(child: Text('No meeting data'));
    }

    return ListView(
      padding: const EdgeInsets.all(16),
      children: [
        _buildHeader(),
        const SizedBox(height: 16),
        _buildDetails(),
        if (_meeting!.webLink != null &&
            _status != MeetingStatus.cancelled) ...[
          const SizedBox(height: 16),
          _buildActions(),
        ],
      ],
    );
  }

  Widget _buildHeader() {
    return Card(
      child: Padding(
        padding: const EdgeInsets.all(16),
        child: Row(
          children: [
            CircleAvatar(
              radius: 40,
              backgroundColor:
                  Theme.of(context).colorScheme.primary.withValues(alpha: 0.1),
              child: Icon(
                Icons.video_call,
                color: Theme.of(context).colorScheme.primary,
                size: 32,
              ),
            ),
            const SizedBox(width: 16),
            Expanded(
              child: Text(
                _meeting!.title,
                style: Theme.of(context).textTheme.titleLarge?.copyWith(
                      fontWeight: FontWeight.bold,
                    ),
              ),
            ),
          ],
        ),
      ),
    );
  }

  Widget _buildDetails() {
    final items = <Widget>[];

    if (_meeting!.start != null) {
      items.add(_buildInfoRow(
        'Start Time',
        formatDateTime(_meeting!.start),
        Icons.schedule,
      ));
    }

    if (_meeting!.end != null) {
      items.add(_buildInfoRow(
        'End Time',
        formatDateTime(_meeting!.end),
        Icons.schedule,
      ));
    }

    if (_status case final status?) {
      items.add(_buildInfoRow(
        'Status',
        status.label,
        Icons.monitor_heart_outlined,
      ));
    }

    if (_meeting!.sipAddress != null) {
      items.add(_buildInfoRow(
        'SIP Address',
        _meeting!.sipAddress!,
        Icons.phone,
        copyable: true,
      ));
    }

    if (_meeting!.webLink != null) {
      items.add(_buildInfoRow(
        'Web Link',
        _meeting!.webLink!,
        Icons.link,
        copyable: true,
      ));
    }

    if (_meeting!.created != null) {
      items.add(_buildInfoRow(
        'Created',
        formatDateTime(_meeting!.created),
        Icons.calendar_today,
      ));
    }

    if (_meeting!.updated != null) {
      items.add(_buildInfoRow(
        'Updated',
        formatDateTime(_meeting!.updated),
        Icons.update,
      ));
    }

    if (items.isEmpty) {
      return const SizedBox.shrink();
    }

    return Card(
      child: Column(children: items),
    );
  }

  Widget _buildInfoRow(String label, String value, IconData icon,
      {bool copyable = false}) {
    return ListTile(
      leading: Icon(icon, color: Theme.of(context).colorScheme.primary),
      title: Text(label),
      subtitle: Text(value),
      trailing: copyable
          ? IconButton(
              icon: const Icon(Icons.copy),
              onPressed: () {
                Clipboard.setData(ClipboardData(text: value));
                ScaffoldMessenger.of(context).showSnackBar(
                  SnackBar(content: Text('$label copied to clipboard')),
                );
              },
            )
          : null,
    );
  }

  Widget _buildActions() {
    return Card(
      child: Padding(
        padding: const EdgeInsets.all(16),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            if (_meeting!.webLink != null)
              ElevatedButton.icon(
                onPressed: () async {
                  await launchUrlString(_meeting!.webLink!);
                },
                icon: const Icon(Icons.video_call),
                label: const Text('Join Meeting'),
              ),
          ],
        ),
      ),
    );
  }
}
