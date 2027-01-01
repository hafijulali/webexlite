import 'dart:async';
import 'dart:math' as math;
import 'package:flutter/foundation.dart';
import 'package:hive_ce/hive.dart';
import 'package:uuid/uuid.dart';
import 'package:webexapis/core/apicontract.dart';
import '../services/automatic_database_recovery.dart';
import '../services/protected_database_box.dart';
import '../services/startup_failure.dart';
import 'account_model.dart';

/// Credentials and recovery journals live only in the protected catalog box.
class AccountRepository extends ChangeNotifier {
  AccountRepository(
      {required this.accountsBox,
      required this.settingsBox,
      String Function()? createUid})
      : _createUid = createUid ?? const Uuid().v4;
  final Box<dynamic> accountsBox;
  final Box<dynamic> settingsBox;
  final String Function() _createUid;
  static const journalKey = '__account_journal__';
  static const stateKey = 'accountState';
  Map<String, AccountRecord> _records = {};
  AccountState _state = const AccountState();
  Future<void> _writes = Future.value();
  final Object _exclusiveZoneKey = Object();
  bool _writeReady = true;
  List<AccountRecord> get accounts => List.unmodifiable(_records.values);
  AccountState get state => _state;
  AccountRecord? get(String uid) => _records[uid];
  Map<String, dynamic> snapshotRecords() => {
        for (final entry in _records.entries) entry.key: entry.value.toMap(),
      };

  Future<T> _serialize<T>(Future<T> Function() action,
      {bool allowRecovery = false}) {
    if (Zone.current[_exclusiveZoneKey] == true) {
      return Future.error(StateError(
          'Do not call serialized repository methods inside runExclusive'));
    }
    final result = _writes.then((_) {
      databaseRecovery?.checkAccess();
      if (!_writeReady && !allowRecovery) {
        throw StateError('Account catalog requires successful recovery');
      }
      return action();
    });
    _writes = result.then<void>((_) {}, onError: (Object _, StackTrace __) {});
    return result;
  }

  /// Serializes a coherent snapshot or coordinator-owned raw catalog restore.
  /// The callback MUST NOT invoke another serialized repository method; that
  /// would wait for itself. Such nesting is rejected immediately, not queued.
  /// Restore callers MUST set [reloadAfter] so restored rows (or rollback rows
  /// after an error) become authoritative before any queued writer is released.
  /// Invalid restored metadata fences writes until explicit recovery succeeds.
  /// [allowRecovery] is reserved for a user-confirmed raw restore protected by
  /// an independently durable restore fence. It never permits normal writes or
  /// bypasses the final validation required to re-enable the repository.
  Future<T> runExclusive<T>(Future<T> Function() action,
          {bool reloadAfter = false, bool allowRecovery = false}) =>
      _serialize(() async {
        try {
          return await runZoned(action, zoneValues: {_exclusiveZoneKey: true});
        } finally {
          if (reloadAfter) {
            // Notify outside the nested-call guard's zone, but still inside the
            // queue. A listener may schedule ordinary account reconciliation.
            _load();
            notifyListeners();
          }
        }
      }, allowRecovery: allowRecovery);

  static Map<String, AccountRecord> _validate(
      Map<dynamic, dynamic> records, AccountState state) {
    state.validate();
    final result = <String, AccountRecord>{};
    final identities = <(String, String)>{};
    for (final entry in records.entries) {
      if (entry.key is! String || entry.value is! Map) {
        throw const FormatException('Invalid account catalog');
      }
      final uid = entry.key as String;
      validateAccountUid(uid);
      final record = AccountRecord.fromMap(entry.value as Map);
      if (record.uid != uid ||
          !identities.add((record.webexEnvironment, record.userId))) {
        throw const FormatException('Invalid account identity binding');
      }
      result[uid] = record;
    }
    if (state.activeUid != null && result[state.activeUid]?.token == null) {
      throw const FormatException('Invalid selected account');
    }
    return result;
  }

  Future<void> recover() => _serialize(() async {
        try {
          await withLocalDatabaseRecovery(_recover);
        } catch (error) {
          if (isDatabaseIoFailure(error) || error is TypeError) {
            reportTerminalDatabaseFailure(error,
                phase: StartupPhase.accountRecovery);
          }
          rethrow;
        }
      }, allowRecovery: true);

  Future<void> _recover() async {
    final journal = accountsBox.get(journalKey);
    if (journal != null) {
      if (journal is! Map || journal['state'] is! Map) {
        throw const FormatException('Invalid account journal');
      }
      final state = AccountState.fromMap(journal['state'] as Map);
      final Map<dynamic, dynamic> records;
      if (journal['records'] is Map) {
        records = journal['records'] as Map;
      } else {
        records = {
          for (final key in accountsBox.keys)
            if (key != journalKey) key: accountsBox.get(key)
        };
        records[journal['uid']] = journal['record'];
      }
      final checked = _validate(records, state);
      await _apply(checked, state);
    }
    _load();
    notifyListeners();
  }

  Future<void> reload() => recover();
  void _load() {
    _writeReady = false;
    final rawState = settingsBox.get(stateKey);
    final state = rawState == null
        ? const AccountState()
        : AccountState.fromMap(rawState as Map);
    _records = _validate({
      for (final key in accountsBox.keys)
        if (key != journalKey) key: accountsBox.get(key)
    }, state);
    _state = state;
    _writeReady = true;
  }

  Future<void> _apply(
      Map<String, AccountRecord> records, AccountState state) async {
    final removed = accountsBox.keys
        .where((key) => key != journalKey && !records.containsKey(key))
        .toList();
    await accountsBox.deleteAll(removed);
    await accountsBox.putAll(
        {for (final entry in records.entries) entry.key: entry.value.toMap()});
    await accountsBox.flush();
    await settingsBox.put(stateKey, state.toMap());
    await settingsBox.flush();
    await accountsBox.delete(journalKey);
    await accountsBox.flush();
  }

  Future<void> _commit(Map<String, AccountRecord> records, AccountState state,
      {bool Function()? canWrite}) async {
    void check() {
      if (canWrite != null && !canWrite()) {
        throw StateError('Account operation superseded');
      }
    }

    final checked = _validate(
        {for (final entry in records.entries) entry.key: entry.value.toMap()},
        state);
    final previous = Map<String, AccountRecord>.of(_records);
    final previousState = _state;
    check();
    final nextRows = <dynamic, dynamic>{
      for (final entry in checked.entries) entry.key: entry.value.toMap()
    };
    final previousRows = <dynamic, dynamic>{
      for (final entry in previous.entries) entry.key: entry.value.toMap()
    };
    final intended = {'records': nextRows, 'state': state.toMap()};
    final rollback = {'records': previousRows, 'state': previousState.toMap()};
    // Reserve room for the journal, commit and possible rollback before
    // publishing any of them. The account repository owns this writer queue.
    await preflightHiveTransaction(
        accountsBox,
        [
          {journalKey: intended},
          nextRows,
          {journalKey: rollback},
          previousRows,
        ],
        tombstoneBytes: (checked.length + previous.length + 2) * 160);
    await preflightHiveTransaction(settingsBox, [
      {stateKey: state.toMap()},
      {stateKey: previousState.toMap()},
    ]);
    check();
    await withLocalDatabaseRecovery(() async {
      // A failure writing or flushing the intent may leave it durable. Undo
      // the intent just like a failed application before releasing the queue.
      try {
        await accountsBox.put(journalKey, intended);
        await accountsBox.flush();
        check();
        await _apply(checked, state);
        check();
      } catch (_) {
        try {
          await accountsBox.put(journalKey, rollback);
          await accountsBox.flush();
          await _apply(previous, previousState);
        } catch (rollbackError) {
          _writeReady = false;
          reportTerminalDatabaseFailure(rollbackError);
          rethrow;
        }
        rethrow;
      }
    });
    _records = checked;
    _state = state;
    notifyListeners();
  }

  Future<AccountRecord> upsertVerified(VerifiedAccount verified,
          {bool Function()? canWrite, bool requiresAppLoginSecret = false}) =>
      _serialize(() async {
        AccountRecord? old;
        for (final record in accounts) {
          if (record.userId == verified.userId &&
              record.webexEnvironment == verified.webexEnvironment) {
            old = record;
          }
        }
        final uid = old?.uid ?? _createUid();
        if (old == null && _records.containsKey(uid)) {
          throw StateError('Account UID collision');
        }
        final record = AccountRecord(
            uid: uid,
            userId: verified.userId,
            webexEnvironment: verified.webexEnvironment,
            userEmail: verified.userEmail,
            displayName: verified.displayName,
            token: verified.token,
            credentialRevision: (old?.credentialRevision ?? 0) + 1,
            notificationEpoch: (old?.notificationEpoch ?? 0) + 1,
            requiresAppLoginSecret: requiresAppLoginSecret,
            authState: AccountAuthState.signedIn);
        await _commit(
            {..._records, record.uid: record},
            AccountState(
                activeUid: _state.activeUid,
                selectionRevision: _state.selectionRevision,
                catalogRevision: _state.catalogRevision + 1),
            canWrite: canWrite);
        return record;
      });

  /// Adopts a saved credential into a new, explicitly staged namespace. Cached
  /// identity is not remote verification and may never rebind another account.
  Future<AccountRecord> adoptSavedCredential(AccountRecord candidate,
          {bool Function()? canWrite}) =>
      _serialize(() async {
        final old = get(candidate.uid);
        if (canWrite != null && !canWrite()) {
          throw StateError('Account operation superseded');
        }
        if (old != null) {
          if (old.userId != candidate.userId ||
              old.webexEnvironment != candidate.webexEnvironment ||
              old.authState != AccountAuthState.signedIn ||
              !mapEquals(old.token?.toJson(), candidate.token?.toJson())) {
            throw StateError('Saved credential handoff changed');
          }
          return old;
        }
        if (candidate.token == null ||
            candidate.authState != AccountAuthState.signedIn ||
            accounts.any((record) =>
                record.userId == candidate.userId &&
                record.webexEnvironment == candidate.webexEnvironment)) {
          throw StateError('Saved identity already belongs to another account');
        }
        await _commit(
            {..._records, candidate.uid: candidate},
            AccountState(
                activeUid: _state.activeUid,
                selectionRevision: _state.selectionRevision,
                catalogRevision: _state.catalogRevision + 1),
            canWrite: canWrite);
        return candidate;
      });

  /// Retires the historical preflight flag locally, without changing identity
  /// or credentials. Revision checks keep sign-out/refresh/restore authoritative.
  Future<AccountRecord> resumeSavedCredential(String uid, int expectedRevision,
          {bool Function()? canWrite}) =>
      _serialize(() async {
        final old = get(uid);
        if (old == null ||
            old.token == null ||
            old.credentialRevision != expectedRevision ||
            (canWrite != null && !canWrite())) {
          throw StateError('Saved credential changed');
        }
        if (old.authState == AccountAuthState.signedIn) {
          return old;
        }
        final record = AccountRecord(
            uid: old.uid,
            userId: old.userId,
            webexEnvironment: old.webexEnvironment,
            userEmail: old.userEmail,
            displayName: old.displayName,
            token: old.token,
            credentialRevision: old.credentialRevision + 1,
            notificationEpoch: old.notificationEpoch,
            requiresAppLoginSecret: old.requiresAppLoginSecret,
            authState: AccountAuthState.signedIn);
        await _commit(
            {..._records, uid: record},
            AccountState(
                activeUid: _state.activeUid,
                selectionRevision: _state.selectionRevision,
                catalogRevision: _state.catalogRevision + 1),
            canWrite: canWrite);
        return record;
      });
  Future<bool> persistRefresh(String uid, int expectedRevision, Token token) =>
      _serialize(() async {
        final old = get(uid);
        if (old == null ||
            old.token == null ||
            old.authState != AccountAuthState.signedIn ||
            old.credentialRevision != expectedRevision) {
          return false;
        }
        final record = AccountRecord(
            uid: uid,
            userId: old.userId,
            webexEnvironment: old.webexEnvironment,
            userEmail: old.userEmail,
            displayName: old.displayName,
            token: token,
            credentialRevision: old.credentialRevision + 1,
            notificationEpoch: old.notificationEpoch,
            requiresAppLoginSecret: old.requiresAppLoginSecret,
            authState: AccountAuthState.signedIn);
        await _commit(
            {..._records, uid: record},
            AccountState(
                activeUid: _state.activeUid,
                selectionRevision: _state.selectionRevision,
                catalogRevision: _state.catalogRevision + 1));
        return true;
      });
  Future<void> select(String? uid, {bool Function()? canWrite}) =>
      _serialize(() async {
        if (canWrite != null && !canWrite()) {
          throw StateError('Account operation superseded');
        }
        if (uid == _state.activeUid) return;
        await _commit(
            _records,
            AccountState(
                activeUid: uid,
                selectionRevision: _state.selectionRevision + 1,
                catalogRevision: _state.catalogRevision),
            canWrite: canWrite);
      });
  Future<void> signOut(String uid) => _serialize(() async {
        final old = get(uid);
        if (old == null) throw StateError('Unknown account');
        final selected = _state.activeUid == uid;
        await _commit(
            {
              ..._records,
              uid: AccountRecord(
                  uid: uid,
                  userId: old.userId,
                  webexEnvironment: old.webexEnvironment,
                  userEmail: old.userEmail,
                  displayName: old.displayName,
                  credentialRevision: old.credentialRevision + 1,
                  notificationEpoch: old.notificationEpoch + 1,
                  requiresAppLoginSecret: old.requiresAppLoginSecret,
                  authState: AccountAuthState.signInRequired)
            },
            AccountState(
                activeUid: selected ? null : _state.activeUid,
                selectionRevision:
                    _state.selectionRevision + (selected ? 1 : 0),
                catalogRevision: _state.catalogRevision + 1));
      });
  Future<void> replaceRecords(
      Map<String, dynamic> records, AccountState state) async {
    // Validate and clone synchronously before enqueuing any destructive work.
    final checked = _validate(records, state);
    await _serialize(() => _commit(
        checked,
        AccountState(
            activeUid: state.activeUid,
            selectionRevision:
                math.max(state.selectionRevision, _state.selectionRevision + 1),
            catalogRevision:
                math.max(state.catalogRevision, _state.catalogRevision + 1))));
  }
}
