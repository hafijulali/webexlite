import 'dart:async';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:hive_ce/hive.dart';
import 'package:webexlite/core/services/message_drafts.dart';
import 'package:webexlite/core/accounts/account_storage.dart';
import 'package:webexlite/core/services/protected_database_box.dart';

class _FailingDraftBox extends Fake implements Box<dynamic> {
  _FailingDraftBox(this.delegate);
  final Box<dynamic> delegate;
  @override
  String get name => delegate.name;
  @override
  bool get isOpen => delegate.isOpen;
  @override
  dynamic get(dynamic key, {dynamic defaultValue}) =>
      delegate.get(key, defaultValue: defaultValue);
  @override
  Future<void> put(dynamic key, dynamic value) =>
      Future.error(StateError('Private synthetic disk diagnostic'));
}

class _GatedDraftBox extends Fake implements Box<dynamic> {
  _GatedDraftBox(this.delegate);
  final Box<dynamic> delegate;
  Completer<void>? putGate;
  Completer<void>? deleteGate;

  @override
  String get name => delegate.name;
  @override
  bool get isOpen => delegate.isOpen;
  @override
  String? get path => null;
  @override
  dynamic get(dynamic key, {dynamic defaultValue}) =>
      delegate.get(key, defaultValue: defaultValue);
  @override
  Future<void> put(dynamic key, dynamic value) async {
    await putGate?.future;
    await delegate.put(key, value);
  }

  @override
  Future<void> delete(dynamic key) async {
    await deleteGate?.future;
    await delegate.delete(key);
  }
}

void main() {
  const uidA = '11111111-1111-4111-8111-111111111111';
  const uidB = '22222222-2222-4222-8222-222222222222';
  const room = DraftTarget('room-a');
  const thread = DraftTarget('room-a', parentId: 'root');
  late Directory directory;
  late Box<dynamic> boxA;
  late Box<dynamic> boxB;
  late MessageDrafts drafts;

  setUp(() async {
    directory = await Directory.systemTemp.createTemp('message-drafts-');
    Hive.init(directory.path);
    boxA =
        await Hive.openBox<dynamic>(AccountStorage.namespace(uidA, 'drafts'));
    boxB =
        await Hive.openBox<dynamic>(AccountStorage.namespace(uidB, 'drafts'));
    drafts = MessageDrafts();
  });
  tearDown(() async {
    drafts.detach();
    await drafts.drain;
    await Hive.close();
    await directory.delete(recursive: true);
  });

  test('room, thread and account drafts are durable and disjoint', () async {
    final a = drafts.bind(accountUid: uidA, box: boxA);
    a.write(room, {'text': 'Room draft'});
    a.write(thread, {'text': 'Thread draft'});
    drafts.bind(accountUid: uidB, box: boxB).write(room, {'text': 'B draft'});
    await drafts.drain;
    await boxA.close();
    boxA =
        await Hive.openBox<dynamic>(AccountStorage.namespace(uidA, 'drafts'));
    final reopened = drafts.bind(accountUid: uidA, box: boxA);
    expect(reopened.read(room)!.snapshot['text'], 'Room draft');
    expect(reopened.read(thread)!.snapshot['text'], 'Thread draft');
    expect(reopened.read(const DraftTarget('room-b')), isNull);
  });

  test('success clears only matching revision, including unmounted send',
      () async {
    final lease = drafts.bind(accountUid: uidA, box: boxA);
    final sent = lease.write(room, {'text': 'Submitted'})!;
    final newer = lease.write(room, {'text': 'Newer keystrokes'})!;
    expect(lease.clearIfRevision(room, sent), isFalse);
    expect(lease.read(room)!.revision, newer);
    expect(lease.clearIfRevision(room, newer), isTrue);
    expect(lease.read(room), isNull);
    await drafts.drain;
  });

  test('a deferred delete cannot publish or reload the submitted draft',
      () async {
    final gated = _GatedDraftBox(boxA);
    final box = ProtectedDatabaseBox(gated, byteLimit: 64 * 1024 * 1024);
    final lease = drafts.bind(accountUid: uidA, box: box);
    final sent = lease.write(room, {'text': 'Submitted'})!;
    await drafts.drain;
    final changes = <StoredMessageDraft?>[];
    final reported = Completer<void>();
    final subscription = lease.watch(room).listen((draft) {
      changes.add(draft);
      if (!reported.isCompleted) reported.complete();
    });
    addTearDown(subscription.cancel);
    final delete = gated.deleteGate = Completer<void>();
    try {
      expect(lease.clearIfRevision(room, sent), isTrue);
      await Future<void>.delayed(Duration.zero);
      expect(boxA.get(room.key)['revision'], sent);
      expect(changes.map((draft) => draft?.snapshot['text']), isEmpty);
      expect(lease.read(room), isNull, reason: 'A remount reads the lease');
    } finally {
      delete.complete();
      await drafts.drain;
    }
    await reported.future.timeout(const Duration(seconds: 3));
    expect(changes, [null]);
    expect(boxA.containsKey(room.key), isFalse);
  });

  test('a later draft survives a queued clear even before its write lands',
      () async {
    final gated = _GatedDraftBox(boxA);
    final box = ProtectedDatabaseBox(gated, byteLimit: 64 * 1024 * 1024);
    final lease = drafts.bind(accountUid: uidA, box: box);
    final sent = lease.write(room, {'text': 'Repeated text'})!;
    await drafts.drain;
    final delete = gated.deleteGate = Completer<void>();
    final put = gated.putGate = Completer<void>();
    late final String newer;
    try {
      expect(lease.clearIfRevision(room, sent), isTrue);
      newer = lease.write(room, {'text': 'Repeated text'})!;
      expect(newer, isNot(sent));
      expect(lease.read(room)?.revision, newer);
      final change = lease.watch(room).first;
      delete.complete();
      expect(
          (await change.timeout(const Duration(seconds: 3)))?.revision, newer);
      expect(boxA.containsKey(room.key), isFalse);
    } finally {
      if (!delete.isCompleted) delete.complete();
      put.complete();
      await drafts.drain;
    }
    expect(boxA.get(room.key)['revision'], newer);
  });

  test('a failed queued delete reports the failure and keeps the stored draft',
      () async {
    final gated = _GatedDraftBox(boxA);
    final box = ProtectedDatabaseBox(gated, byteLimit: 64 * 1024 * 1024);
    final lease = drafts.bind(accountUid: uidA, box: box);
    final sent = lease.write(room, {'text': 'Submitted'})!;
    await drafts.drain;
    final changes = <StoredMessageDraft?>[];
    final subscription = lease.watch(room).listen(changes.add);
    addTearDown(subscription.cancel);
    final delete = gated.deleteGate = Completer<void>();
    expect(lease.clearIfRevision(room, sent), isTrue);
    await Future<void>.delayed(Duration.zero);
    delete.completeError(StateError('Private synthetic delete failure'));
    await expectLater(drafts.drain, throwsStateError);
    expect(changes, isEmpty);
    expect(lease.read(room)?.revision, sent);
  });

  test('caret updates persist without advancing the submitted content revision',
      () async {
    final lease = drafts.bind(accountUid: uidA, box: boxA);
    final sent = lease.write(room, {
      'text': 'Submitted',
      'mentions': [],
      'selectionBase': 9,
      'selectionExtent': 9,
    });
    final focused = lease.write(room, {
      'text': 'Submitted',
      'mentions': [],
      'selectionBase': 0,
      'selectionExtent': 0,
    });
    expect(focused, sent);
    expect(lease.read(room)!.snapshot['selectionBase'], 0);
    expect(lease.clearIfRevision(room, sent!), isTrue);
    await drafts.drain;
  });

  test('changed chosen mentions advance revision even when text is unchanged',
      () {
    final lease = drafts.bind(accountUid: uidA, box: boxA);
    final plain = lease.write(room, {'text': '@Alice', 'mentions': []});
    final mentioned = lease.write(room, {
      'text': '@Alice',
      'mentions': [
        {'start': 0, 'end': 6, 'personId': 'synthetic-person', 'name': 'Alice'}
      ],
    });
    expect(mentioned, isNot(plain));
    expect(lease.clearIfRevision(room, plain!), isFalse);
  });

  test(
      'detach synchronously fences obsolete callbacks and drains accepted writes',
      () async {
    final lease = drafts.bind(accountUid: uidA, box: boxA);
    final sent = lease.write(room, {'text': 'Accepted'})!;
    drafts.detach();
    expect(lease.write(room, {'text': 'Stale callback'}), isNull);
    expect(lease.clearIfRevision(room, sent), isFalse);
    await drafts.drain;
    await boxA.clear(); // models a validated restore after its drain barrier.
    drafts.bind(accountUid: uidA, box: boxA);
    expect(lease.write(room, {'text': 'Old lease after restore'}), isNull);
    expect(boxA.values, isEmpty);
  });

  test(
      'same UID and box refresh preserves lease; account switch invalidates it',
      () {
    final lease = drafts.bind(accountUid: uidA, box: boxA);
    expect(drafts.bind(accountUid: uidA, box: boxA), same(lease));
    drafts.bind(accountUid: uidB, box: boxB);
    expect(lease.write(room, {'text': 'Old account'}), isNull);
  });

  test('foreign physical boxes cannot be bound to another account', () {
    expect(() => drafts.bind(accountUid: uidA, box: boxB), throwsArgumentError);
  });

  test('malformed stored records are ignored without changing the box',
      () async {
    final lease = drafts.bind(accountUid: uidA, box: boxA);
    await boxA.put(room.key, {
      'version': 99,
      'snapshot': {'text': 'Future'}
    });
    expect(lease.read(room), isNull);
    expect(boxA.get(room.key)['version'], 99);
  });

  test('drain reports accepted write failure without disclosing private errors',
      () async {
    final lease = drafts.bind(accountUid: uidA, box: _FailingDraftBox(boxA));
    expect(lease.write(room, {'text': 'Still visible in composer'}), isNotNull);
    drafts.detach();
    await expectLater(
        drafts.drain,
        throwsA(isA<StateError>().having((error) => error.toString(),
            'safe diagnostic', isNot(contains('Private synthetic')))));
    expect(boxA.values, isEmpty);
  });
}
