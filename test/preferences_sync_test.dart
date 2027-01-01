import 'package:flutter_test/flutter_test.dart';
import 'package:webexlite/core/services/preferences_sync.dart';

class _Transport implements PreferenceSyncTransport {
  _Transport(this.messages);

  final List<PreferenceSyncMessage> messages;
  final appended = <String>[];

  @override
  Future<List<PreferenceSyncMessage>> read(String roomId) async => messages;

  @override
  Future<void> append(String roomId, String text) async {
    appended.add(text);
  }
}

void main() {
  test('blank destinations are disabled and configured IDs are distinct', () {
    expect(
        parsePreferenceStores([
          {'favorites': ''},
          {'sections': ''},
          {'settings': ''}
        ]),
        isEmpty);
    expect(
        parsePreferenceStores([
          {'settings': 'space-a'}
        ]),
        {PreferenceStore.settings: 'space-a'});
    expect(
        () => parsePreferenceStores([
              {'settings': 'one'},
              {'sections': 'one'}
            ]),
        throwsFormatException);
  });

  test('sync reads owner records and appends only local winners', () async {
    const remote = PreferenceChange('theme', 'light', 1, 'device-a');
    const local = PreferenceChange('theme', 'dark', 2, 'device-b');
    const other = PreferenceChange('locale', 'en', 1, 'device-b');
    final transport = _Transport([
      PreferenceSyncMessage(
        id: 'remote-id',
        authorId: 'owner',
        text: 'webexlite-preference-v1:${remote.encode()}',
      ),
      const PreferenceSyncMessage(
        id: 'other-user',
        authorId: 'someone-else',
        text: 'webexlite-preference-v1:{"schema":1}',
      ),
      const PreferenceSyncMessage(
        id: 'unrelated',
        authorId: 'owner',
        text: 'ordinary message',
      ),
    ]);

    final result = await PreferenceSyncEngine(transport).synchronize(
      roomId: 'owner-room',
      ownerId: 'owner',
      deviceId: 'device-b',
      local: [local, other],
    );

    expect(result.changes['theme']?.value, 'dark');
    expect(result.changes['locale']?.value, 'en');
    expect(result.uploaded, 2);
    expect(transport.appended, [
      'webexlite-preference-v1:${local.encode()}',
      'webexlite-preference-v1:${other.encode()}',
    ]);
  });

  test('synchronize leaves blank configured spaces inactive', () async {
    final transport = _Transport(const []);
    final result = await PreferenceSyncEngine(transport).synchronize(
      roomId: '',
      ownerId: 'owner',
      deviceId: 'device',
      local: const [PreferenceChange('theme', 'dark', 1, 'device')],
    );
    expect(result.changes, isEmpty);
    expect(result.uploaded, 0);
    expect(transport.appended, isEmpty);
  });

  test('merge preserves unrelated changes and retains deletions', () {
    const removed = PreferenceChange('favorite-a', null, 2, 'a');
    const stale = PreferenceChange('favorite-a', true, 1, 'b');
    const theme = PreferenceChange('theme', 'dark', 1, 'b');
    final decoded = PreferenceChange.decode(theme.encode());
    for (final changes in [
      [removed, stale, decoded],
      [decoded, stale, removed]
    ]) {
      final merged = mergePreferenceChanges(changes);
      expect(merged['favorite-a']?.value, isNull);
      expect(merged['favorite-a']?.revision, 2);
      expect(merged['theme']?.value, 'dark');
    }
  });
}
