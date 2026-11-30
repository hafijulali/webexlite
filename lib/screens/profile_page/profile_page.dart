import 'package:flutter/material.dart';
import 'package:packer/utils/date_time_utils.dart';
import 'package:packer/widgets/app_bar.dart';
import 'package:webexapis/webexapis.dart';
import 'package:provider/provider.dart';

import '../../init.dart';

class ProfilePage extends StatefulWidget {
  final String? roomId;
  final String? personEmail;

  const ProfilePage({
    super.key,
    this.roomId,
    this.personEmail,
  });

  @override
  State<ProfilePage> createState() => _ProfilePageState();
}

class _ProfilePageState extends State<ProfilePage> {
  Map<String, dynamic>? _profileData;
  bool _isLoading = true;
  String? _error;
  String _title = 'Profile';

  @override
  void initState() {
    super.initState();
    _loadProfile();
  }

  Future<void> _loadProfile() async {
    final generation = currentAccountGeneration;
    final userDatabase = currentUserDatabase;
    final activeApi = activeWebexApi.value;
    bool ownsRequest() =>
        mounted &&
        generation == currentAccountGeneration &&
        identical(userDatabase, currentUserDatabase) &&
        identical(activeApi, activeWebexApi.value);
    try {
      Map<String, dynamic>? data;

      if (widget.roomId != null) {
        _title = 'Room Details';
        // Fetch room details
        final webexApis = context.read<WebexApis>();
        final roomResponse = await webexApis.getRoom(widget.roomId!);
        if (roomResponse['id'] != null) {
          data = roomResponse;
        }
      } else if (widget.personEmail != null) {
        _title = 'Person Details';
        // Fetch person details
        final webexApis = context.read<WebexApis>();
        final peopleResponse =
            await webexApis.getPeople(email: widget.personEmail);
        if (peopleResponse['items'] != null &&
            (peopleResponse['items'] as List).isNotEmpty) {
          data = peopleResponse['items'][0];
        }
      } else {
        // Default: show current user profile
        _title = 'Profile';

        // First try to get from cache
        final userDataRaw = userDatabase?.get('me');
        if (userDataRaw != null) {
          data = Map<String, dynamic>.from(userDataRaw as Map);
        } else {
          // Fetch from API if not cached
          final webexApis = context.read<WebexApis>();
          final meResponse = await webexApis.getMe();
          if (!ownsRequest()) {
            return;
          }
          if (meResponse['id'] != null) {
            await userDatabase?.put('me', meResponse);
            if (!ownsRequest()) {
              return;
            }
            currentUserEmail = _profileEmail(meResponse);
            data = meResponse;
          }
        }
      }

      if (!ownsRequest()) {
        return;
      }
      setState(() {
        _profileData = data;
        _isLoading = false;
      });
    } catch (_) {
      if (!ownsRequest()) {
        return;
      }
      setState(() {
        _error = 'Could not load this profile. Try again.';
        _isLoading = false;
      });
    }
  }

  String? _profileEmail(Map<String, dynamic> data) {
    final emails = data['emails'];
    if (emails is List) {
      for (final email in emails.whereType<String>()) {
        if (email.trim().isNotEmpty) {
          return email.trim();
        }
      }
    }
    final email = data['email'];
    return email is String && email.trim().isNotEmpty ? email.trim() : null;
  }

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      appBar: PackerAppBar(
        actions: const [],
        center: Text(_title),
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
          ],
        ),
      );
    }

    if (_profileData == null) {
      return const Center(child: Text('No profile data'));
    }

    return ListView(
      padding: const EdgeInsets.all(16),
      children: [
        _buildHeader(),
        const SizedBox(height: 16),
        _buildInfoCard(),
      ],
    );
  }

  Widget _buildHeader() {
    final displayName =
        _profileData!['displayName'] ?? _profileData!['title'] ?? 'Unknown';

    return Card(
      child: Padding(
        padding: const EdgeInsets.all(16),
        child: Row(
          children: [
            CircleAvatar(
              radius: 40,
              backgroundColor:
                  Theme.of(context).colorScheme.primary.withValues(alpha: 0.1),
              child: Text(
                displayName.substring(0, 1).toUpperCase(),
                style: TextStyle(
                  fontSize: 32,
                  color: Theme.of(context).colorScheme.primary,
                ),
              ),
            ),
            const SizedBox(width: 16),
            Expanded(
              child: Text(
                displayName,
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

  Widget _buildInfoCard() {
    final items = <Widget>[];

    // Fields for person
    if (_profileData!['displayName'] != null) {
      items.add(_buildInfoRow(
        'Display Name',
        _profileData!['displayName'] as String,
        Icons.person,
      ));
    }

    final email = _profileEmail(_profileData!);
    if (email != null) {
      items.add(_buildInfoRow(
        'Email',
        email,
        Icons.email,
      ));
    }

    if (_profileData!['nickName'] != null) {
      items.add(_buildInfoRow(
        'Nickname',
        _profileData!['nickName'] as String,
        Icons.alternate_email,
      ));
    }

    if (_profileData!['orgId'] != null) {
      items.add(_buildInfoRow(
        'Organization ID',
        _profileData!['orgId'] as String,
        Icons.business,
      ));
    }

    // Fields for room
    if (_profileData!['title'] != null) {
      items.add(_buildInfoRow(
        'Title',
        _profileData!['title'] as String,
        Icons.title,
      ));
    }

    if (_profileData!['type'] != null) {
      items.add(_buildInfoRow(
        'Type',
        _profileData!['type'] as String,
        Icons.category,
      ));
    }

    if (_profileData!['id'] != null) {
      items.add(_buildInfoRow(
        'ID',
        _profileData!['id'] as String,
        Icons.tag,
      ));
    }

    if (_profileData!['created'] != null) {
      items.add(_buildInfoRow(
        'Created',
        formatDateTime(parseIso8601Utc(_profileData!['created'] as String)),
        Icons.calendar_today,
      ));
    }

    if (_profileData!['lastActivity'] != null) {
      items.add(_buildInfoRow(
        'Last Activity',
        formatDateTime(parseIso8601Utc(_profileData!['lastActivity'] as String)),
        Icons.access_time,
      ));
    }

    return Card(
      child: Column(
        children: items,
      ),
    );
  }

  Widget _buildInfoRow(String label, String value, IconData icon) {
    return ListTile(
      leading: Icon(icon, color: Theme.of(context).colorScheme.primary),
      title: Text(label),
      subtitle: Text(value),
    );
  }
}
