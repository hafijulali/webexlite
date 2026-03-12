import 'package:flutter/material.dart';
import 'package:packer/widgets/app_bar.dart';

import '../../init.dart';

class ProfilePage extends StatelessWidget {
  const ProfilePage({super.key});

  @override
  Widget build(BuildContext context) {
    final userDataRaw = currentUserDatabase?.get('me');

    Map<String, dynamic>? userData;
    if (userDataRaw != null) {
      userData = Map<String, dynamic>.from(userDataRaw as Map);
    }

    return Scaffold(
      appBar: PackerAppBar(
        actions: const [],
        center: const Text('Profile'),
      ),
      body: userData == null
          ? const Center(child: Text('No profile data'))
          : ListView(
              padding: const EdgeInsets.all(16),
              children: [
                Center(
                  child: CircleAvatar(
                    radius: 50,
                    backgroundColor: Theme.of(context)
                        .colorScheme
                        .primary
                        .withValues(alpha: 0.1),
                    child: Text(
                      (userData['displayName'] as String? ?? 'U')
                          .substring(0, 1)
                          .toUpperCase(),
                      style: TextStyle(
                        fontSize: 40,
                        color: Theme.of(context).colorScheme.primary,
                      ),
                    ),
                  ),
                ),
                const SizedBox(height: 24),
                _buildInfoCard(context, userData),
              ],
            ),
    );
  }

  Widget _buildInfoCard(BuildContext context, Map<String, dynamic> userData) {
    final items = <Widget>[];

    if (userData['displayName'] != null) {
      items.add(_buildInfoRow(
        context,
        'Display Name',
        userData['displayName'] as String,
        Icons.person,
      ));
    }

    if (userData['email'] != null) {
      items.add(_buildInfoRow(
        context,
        'Email',
        userData['email'] as String,
        Icons.email,
      ));
    }

    if (userData['nickName'] != null) {
      items.add(_buildInfoRow(
        context,
        'Nickname',
        userData['nickName'] as String,
        Icons.alternate_email,
      ));
    }

    if (userData['orgId'] != null) {
      items.add(_buildInfoRow(
        context,
        'Organization ID',
        userData['orgId'] as String,
        Icons.business,
      ));
    }

    if (userData['created'] != null) {
      items.add(_buildInfoRow(
        context,
        'Created',
        userData['created'] as String,
        Icons.calendar_today,
      ));
    }

    return Card(
      child: Column(
        children: items,
      ),
    );
  }

  Widget _buildInfoRow(
    BuildContext context,
    String label,
    String value,
    IconData icon,
  ) {
    return ListTile(
      leading: Icon(icon, color: Theme.of(context).colorScheme.primary),
      title: Text(label),
      subtitle: Text(value),
    );
  }
}
