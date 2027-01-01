import 'dart:async';

import 'package:dio/dio.dart';
import '../../core/theme/material_compat.dart';
import 'package:packer/utils/date_time_utils.dart';
import 'package:packer/widgets/app_bar.dart';
import 'package:webexapis/webexapis.dart';
import 'package:webexapis/apis/messaging/webex_messaging_generated.dart'
    show PersonStatus;
import 'package:provider/provider.dart';

import '../../init.dart';
import '../../core/services/cache_strategy.dart';
import '../../core/services/person_cache.dart';
import '../../core/services/history_snapshot_pages.dart';
import '../../core/services/room_inbox_cache.dart';
import '../../core/services/webex_rest_transport.dart';
import '../../core/accounts/account_model.dart';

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
  static final _roomRequests =
      Expando<Map<String, Future<Map<String, dynamic>>>>();
  Map<String, dynamic>? _profileData;
  bool _isLoading = true;
  String? _error;
  String _title = 'Profile';
  int _request = 0;
  CancelToken? _statusRequest;
  String? _roomStatus;
  List<({String label, String number})> _phoneNumbers = const [];
  bool Function()? _ownsRoomStatus;

  @override
  void initState() {
    super.initState();
    _loadProfile();
  }

  @override
  void dispose() {
    _statusRequest?.cancel();
    super.dispose();
  }

  Future<void> _loadRoomStatus(WebexRoomStatusReader reader, String roomId,
      Object? type, String selfId, bool Function() ownsStatus) async {
    if (!ownsStatus()) return;
    final cancelToken = CancelToken();
    _statusRequest = cancelToken;
    try {
      final String? status;
      final phones = <({String label, String number})>[];
      if (type == 'group') {
        status =
            switch (await reader.readAnnouncementMode(roomId, cancelToken)) {
          true => 'Announcement only',
          false => 'Standard',
          null => null,
        };
      } else if (type == 'direct') {
        final profile = reader is WebexDirectProfileReader
            ? await (reader as WebexDirectProfileReader)
                .readDirectProfile(roomId, selfId, cancelToken, ownsStatus)
            : null;
        final presence = reader is WebexDirectProfileReader
            ? profile?.status
            : await reader.readDirectPresence(
                roomId, selfId, cancelToken, ownsStatus);
        for (final phone in profile?.phoneNumbers?.toList() ?? const []) {
          final number = phone.value?.trim();
          if (number == null || number.isEmpty) continue;
          final type = phone.type?.name.replaceAll('_', ' ');
          phones.add((
            label: type == null ? 'Phone' : 'Phone ($type)',
            number: number
          ));
        }
        status = switch (presence) {
          PersonStatus.active => 'Active',
          PersonStatus.inactive => 'Inactive',
          PersonStatus.call => 'In a call',
          PersonStatus.doNotDisturb => 'Do not disturb',
          PersonStatus.meeting => 'In a meeting',
          PersonStatus.outOfOffice => 'Out of office',
          PersonStatus.pending => 'Pending',
          PersonStatus.presenting => 'Presenting',
          _ => null,
        };
      } else {
        return;
      }
      if (ownsStatus() && !cancelToken.isCancelled) {
        setState(() {
          _roomStatus = status;
          _phoneNumbers = phones;
        });
      }
    } catch (_) {
      // The rest of Room Details remains usable without status.
    } finally {
      if (identical(_statusRequest, cancelToken)) _statusRequest = null;
    }
  }

  Future<void> _loadProfile({bool force = false}) async {
    final request = ++_request;
    _statusRequest?.cancel();
    _roomStatus = null;
    _phoneNumbers = const [];
    _ownsRoomStatus = null;
    final generation = currentAccountGeneration;
    final userDatabase = currentUserDatabase;
    final roomBox = roomsDatabase;
    final rooms = roomsStore;
    final settings = settingsDatabase;
    final activeApi = activeWebexApi.value;
    final api = context.read<WebexApis>();
    bool ownsRequest() =>
        mounted &&
        request == _request &&
        generation == currentAccountGeneration &&
        !databaseRestoreInProgress.value &&
        !databaseRestoreNeedsRecovery &&
        identical(userDatabase, currentUserDatabase) &&
        identical(roomBox, roomsDatabase) &&
        identical(activeApi, activeWebexApi.value) &&
        (activeApi == null || identical(activeApi, api)) &&
        identical(api, context.read<WebexApis>());

    void loadRoomStatus(String roomId, Object? type) {
      final account = accountCoordinator?.currentContext;
      final reader = api;
      if (reader is! WebexRoomStatusReader ||
          account == null ||
          !identical(account.api, activeApi) ||
          !identical(account.api, api) ||
          account.account.authState != AccountAuthState.signedIn) {
        return;
      }
      bool ownsStatus() {
        final current = accountCoordinator?.currentContext;
        return ownsRequest() &&
            widget.roomId == roomId &&
            current?.uid == account.uid &&
            current?.epoch == account.epoch &&
            current?.account.authState == AccountAuthState.signedIn &&
            current?.account.userId == account.account.userId &&
            identical(current?.api, api);
      }

      _ownsRoomStatus = ownsStatus;
      unawaited(_loadRoomStatus(reader as WebexRoomStatusReader, roomId, type,
          account.account.userId, ownsStatus));
    }

    if (!ownsRequest()) {
      if (mounted && request == _request) {
        setState(() {
          _profileData = null;
          _isLoading = false;
          _error = 'Profile unavailable for the current account.';
        });
      }
      return;
    }
    if (force) {
      setState(() {
        _error = null;
        _isLoading = _profileData == null;
      });
    }
    try {
      Map<String, dynamic>? data;

      if (widget.roomId != null) {
        _title = 'Room Details';
        final roomId = widget.roomId!;
        final detailKey = '_roomProfile.v1:$roomId';
        var fresh = false;
        try {
          final stored = await rooms?.read(detailKey);
          if (!ownsRequest()) return;
          if (stored is Map) {
            data = _roomRow(stored['data'], roomId);
            fresh = data != null &&
                CacheStrategy.short.isFresh(stored['fetchedAt'],
                    now: DateTime.now(), settings: settings);
          }
          // List rows are useful display seeds, never evidence of full details.
          if (data == null) {
            final row = await rooms?.read(RoomInboxCache.fullRoomKey(roomId));
            if (!ownsRequest()) return;
            data = _roomRow(row, roomId);
          }
          if (data == null) {
            final list = await rooms?.read(RoomInboxCache.legacyRoomsKey);
            if (!ownsRequest()) return;
            if (list is List) {
              for (final item in list) {
                data = _roomRow(item, roomId);
                if (data != null) break;
              }
            }
          }
        } catch (_) {/* Missing/closed room cache must not block details. */}
        if (!ownsRequest()) return;
        if (data != null) {
          setState(() {
            _profileData = data;
            _isLoading = false;
          });
          // A snapshot without a type cannot select the status API.
          if (fresh && !force && data['type'] != null) {
            loadRoomStatus(roomId, data['type']);
            return;
          }
          await afterHistoryFrame();
          if (!ownsRequest()) return;
        }
        final pending = _roomRequests[api] ??= {};
        final requestKey = '$generation/${identityHashCode(roomBox)}/$roomId';
        final response = await pending.putIfAbsent(requestKey, () async {
          try {
            return await api.getRoom(roomId);
          } finally {
            pending.remove(requestKey);
          }
        });
        if (!ownsRequest()) return;
        data = _roomRow(response, roomId);
        if (data == null) throw StateError('Room unavailable');
        loadRoomStatus(roomId, data['type']);
        try {
          if (rooms != null && ownsRequest()) {
            // Never replace the room-list snapshot with a detail response.
            await rooms.putAll({
              detailKey: {
                'data': data,
                'fetchedAt': DateTime.now().millisecondsSinceEpoch,
              },
            }, isCurrent: ownsRequest);
          }
        } catch (_) {/* Fresh details remain usable without persistence. */}
      } else {
        final self = widget.personEmail == null;
        _title = self ? 'Profile' : 'Person Details';
        final cache = PersonCache(api);
        final cached = !self && cache.hasDeferredStore
            ? await cache.readDeferred(email: widget.personEmail)
            : cache.read(email: widget.personEmail, self: self);
        if (!ownsRequest()) return;
        if (cached != null) {
          setState(() {
            _profileData = cached.data;
            _isLoading = false;
          });
          if (!force && cached.isFresh) return;
          await afterHistoryFrame();
          if (!ownsRequest()) return;
        }
        data = await cache.load(
            email: widget.personEmail,
            self: self,
            force: force || (cache.hasDeferredStore && cached != null),
            isCurrent: ownsRequest);
        if (!ownsRequest()) return;
        if (self) currentUserEmail = _profileEmail(data);
      }

      if (!ownsRequest()) {
        return;
      }
      setState(() {
        _profileData = data;
        _isLoading = false;
        _error = null;
      });
    } catch (_) {
      if (!ownsRequest()) {
        return;
      }
      final roomId = widget.roomId;
      if (roomId != null &&
          _profileData?['id'] == roomId &&
          _profileData?['type'] == 'direct') {
        // Cached room metadata can identify a direct room. Presence still
        // requires a fresh roster and a fresh peer lookup on this account.
        loadRoomStatus(roomId, 'direct');
      }
      setState(() {
        _error = 'Could not load this profile. Try again.';
        _isLoading = false;
      });
    }
  }

  Map<String, dynamic>? _roomRow(dynamic value, String roomId) {
    if (value is! Map || value['id'] != roomId) return null;
    final row = Map<String, dynamic>.from(value);
    for (final field in [
      'title',
      'type',
      'nickName',
      'orgId',
      'created',
      'lastActivity',
      'displayName'
    ]) {
      if (row[field] != null && row[field] is! String) return null;
    }
    return row;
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
        leading: const BackButton(),
        actions: [
          IconButton(
              tooltip: 'Refresh profile',
              onPressed: () => _loadProfile(force: true),
              icon: const Icon(Icons.refresh)),
        ],
        center: Text(_title),
      ),
      body: _buildBody(),
    );
  }

  Widget _buildBody() {
    if (_isLoading) {
      return const Center(child: CircularProgressIndicator());
    }

    if (_error != null && _profileData == null) {
      return Center(
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            const Icon(Icons.error_outline, size: 48, color: Colors.red),
            const SizedBox(height: 16),
            Text('Error: $_error'),
            TextButton(
                onPressed: () => _loadProfile(force: true),
                child: const Text('Retry')),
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
        if (_error != null)
          ListTile(
            title: const Text('Could not refresh this profile.'),
            trailing: TextButton(
                onPressed: () => _loadProfile(force: true),
                child: const Text('Retry')),
          ),
        _buildHeader(),
        const SizedBox(height: 16),
        _buildInfoCard(),
      ],
    );
  }

  Widget _buildHeader() {
    final name = _profileData!['displayName'] ?? _profileData!['title'];
    final displayName =
        name is String && name.trim().isNotEmpty ? name : 'Unknown';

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
    final items = <Widget>[
      if (_profileData?['type'] == 'direct' && _ownsRoomStatus?.call() == true)
        for (final phone in _phoneNumbers)
          _buildInfoRow(phone.label, phone.number, Icons.phone_outlined),
    ];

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

    if (widget.roomId != null) {
      items.add(ListenableBuilder(
        listenable:
            Listenable.merge([activeWebexApi, databaseRestoreInProgress]),
        builder: (context, _) => _buildInfoRow(
          'Status',
          (_ownsRoomStatus?.call() ?? false)
              ? _roomStatus ?? 'Unknown'
              : 'Unknown',
          Icons.monitor_heart_outlined,
        ),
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
        formatDateTime(
            parseIso8601Utc(_profileData!['lastActivity'] as String)),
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
