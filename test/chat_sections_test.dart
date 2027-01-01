import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:hive_ce/hive.dart';
import 'package:webexapis/routes/rooms/model.dart';
import 'package:webexlite/core/services/chat_sections.dart';
import 'package:webexlite/init.dart' as app;

void main() {
  late Directory directory;
  late int generation;
  final room = Room(
      id: 'old',
      title: 'Older chat',
      type: 'group',
      creatorId: 'p',
      created: '2026-11-30T00:00:00Z');
  setUp(() async {
    directory = await Directory.systemTemp.createTemp('chat-sections-');
    Hive.init(directory.path);
    app.accountPreferencesDatabase = await Hive.openBox('account-a');
    generation = app.currentAccountGeneration;
  });
  tearDown(() async {
    app.databaseRestoreInProgress.value = false;
    await Hive.close();
    app.accountPreferencesDatabase = null;
    app.currentAccountGeneration = generation;
    await directory.delete(recursive: true);
  });

  test('persists trimmed sections and room snapshots, then removes membership',
      () async {
    final store = ChatSections.capture();
    final id = await store.create(' Tech ');
    await store.setRoom(id, room, included: true);
    final reloaded = ChatSections.capture().sections.single;
    expect(reloaded.name, 'Tech');
    expect(reloaded.rooms.single.title, 'Older chat');
    await store.setRoom(id, room, included: false);
    expect(ChatSections.capture().sections.single.rooms, isEmpty);
  });

  test('pins and order persist and renaming keeps the section identity',
      () async {
    final store = ChatSections.capture();
    expect(store.pinned, {
      'builtin:All',
      'builtin:Unread',
      'builtin:Focused',
      'builtin:Favorites'
    });
    final id = await store.create('Project');
    await store.setRoom(id, room, included: true);
    final custom = 'custom:$id';
    await store.saveLayout([custom, 'builtin:All'], {custom});
    await store.rename(store.sections.single, 'Project work');

    final reloaded = ChatSections.capture();
    expect(reloaded.pinned, {custom});
    expect(reloaded.order(['builtin:All', 'builtin:Unread', custom]),
        [custom, 'builtin:All', 'builtin:Unread']);
    expect(reloaded.sections.single.name, 'Project work');
    expect(reloaded.sections.single.id, id);
    expect(reloaded.sections.single.rooms.single.id, room.id);
  });

  test('rejects empty, duplicate, reserved and excessively long names',
      () async {
    final store = ChatSections.capture();
    await store.create('Tech');
    for (final name in [
      '',
      '  ',
      ' TECH ',
      'All',
      'favorites',
      'Unread',
      '+',
      'x' * 61
    ]) {
      await expectLater(store.create(name), throwsFormatException,
          reason: name);
    }
  });

  test('stale generation and different box cannot mutate next account',
      () async {
    final store = ChatSections.capture();
    app.accountPreferencesDatabase = await Hive.openBox('account-b');
    await expectLater(store.create('Secret'), throwsStateError);
    expect(ChatSections.capture().sections, isEmpty);
    app.accountPreferencesDatabase = Hive.box('account-a');
    app.currentAccountGeneration++;
    await expectLater(store.create('Secret'), throwsStateError);
    expect(ChatSections.capture().sections, isEmpty);
  });

  test('completed restore fences handles opened before restore', () async {
    final store = ChatSections.capture();
    app.databaseRestoreInProgress.value = true;
    app.databaseRestoreInProgress.value = false;
    await expectLater(store.create('Old'), throwsStateError);
    await ChatSections.capture().create('New');
    expect(ChatSections.capture().sections.single.name, 'New');
  });

  test('ignores malformed stored entries and room snapshots', () async {
    await app.accountPreferencesDatabase!.put(ChatSections.storageKey, {
      1: 'bad',
      'bad': {'name': 1},
      'tech': {
        'name': 'Tech',
        'rooms': {'bad': {}, 'good': room.toJson()}
      },
    });
    expect(ChatSections.capture().sections.single.rooms.single.id, 'old');
  });

  test('closed box surfaces a write failure', () async {
    final store = ChatSections.capture();
    await app.accountPreferencesDatabase!.close();
    await expectLater(store.create('Tech'), throwsStateError);
  });

  test('deleting a section preserves other sections and unrelated preferences',
      () async {
    final store = ChatSections.capture();
    await store.create('Tech');
    await store.create('Work');
    await store.setRoom('tech', room, included: true);
    await app.accountPreferencesDatabase!.put('favorites', ['old']);
    await store.delete(store.sections.first);
    expect(store.sections.single.name, 'Work');
    expect(app.accountPreferencesDatabase!.get('favorites'), ['old']);
  });

  test('old section deletion cannot remove a same-name replacement', () async {
    final store = ChatSections.capture();
    await store.create('Tech');
    final original = store.sections.single;
    await store.delete(original);
    await store.create('Tech');
    await expectLater(store.delete(original), throwsStateError);
    expect(store.sections.single.name, 'Tech');
  });

  test('stale handles cannot delete sections after restore', () async {
    final store = ChatSections.capture();
    await store.create('Tech');
    final section = store.sections.single;
    app.databaseRestoreInProgress.value = true;
    app.databaseRestoreInProgress.value = false;
    await expectLater(store.delete(section), throwsStateError);
    expect(ChatSections.capture().sections.single.name, 'Tech');
  });

  test('deletion protects built-in IDs even in imported storage', () async {
    final store = ChatSections.capture();
    await app.accountPreferencesDatabase!.put(ChatSections.storageKey, {
      for (final id in ['all', 'favorites', 'unread', '+'])
        id: {'name': id, 'rooms': <String, dynamic>{}},
    });
    for (final section in store.sections) {
      await expectLater(store.delete(section), throwsStateError);
    }
    expect(store.sections, hasLength(4));
  });

  test('separate handles preserve concurrent creation and membership writes',
      () async {
    final first = ChatSections.capture();
    final second = ChatSections.capture();
    await Future.wait([first.create('Tech'), second.create('Personal')]);
    await Future.wait(
        [first.setRoom('tech', room, included: true), second.create('Work')]);
    expect(first.sections.map((section) => section.name),
        ['Tech', 'Personal', 'Work']);
    expect(first.sections.first.rooms.single.id, room.id);
  });
}
