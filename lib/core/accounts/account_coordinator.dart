import 'dart:async';
import 'package:flutter/foundation.dart';
import 'package:webexapis/core/apicontract.dart';
import 'package:webexapis/webexapis.dart';
import '../services/app_logging.dart';
import '../services/webex_service_session.dart';
import '../services/automatic_database_recovery.dart';
import 'account_model.dart';
import 'account_repository.dart';
import 'account_storage.dart';

class AccountContext {
  const AccountContext(
      {required this.uid,
      required this.epoch,
      required this.api,
      required this.storage,
      required this.account});
  final String uid;
  final int epoch;
  final WebexApis api;
  final AccountBoxes storage;
  final AccountRecord account;
}

/// An exact legacy credential handoff captured before a new OAuth attempt waits.
class LegacyCredentialHandoff {
  const LegacyCredentialHandoff(
      {required this.retire, required this.rollback, required this.isCurrent});
  final Future<void> Function(bool Function() canWrite) retire;
  final Future<bool> Function(int expectedSelectionRevision) rollback;
  final bool Function() isCurrent;
}

/// Owns the only live session. Candidate verification never touches that session.
class AccountCoordinator extends ChangeNotifier {
  AccountCoordinator(
      {required this.repository,
      required this.storage,
      required this.verifyCandidate,
      required this.sessionFactory,
      this.onContext,
      this.awaitUiDisposed,
      this.onTransition,
      this.migrateLegacy,
      this.captureLegacyHandoff,
      this.cancelPendingOAuth,
      DateTime Function()? now})
      : _now = now ?? DateTime.now {
    repository.addListener(_repositoryChanged);
  }
  final AccountRepository repository;
  final AccountStorage storage;
  final Future<VerifiedAccount> Function(Token) verifyCandidate;
  final WebexServiceSession Function(AccountRecord) sessionFactory;
  final void Function(AccountContext?)? onContext;
  final Future<void> Function()? awaitUiDisposed;
  final void Function(bool)? onTransition;
  final Future<bool> Function()? migrateLegacy;
  final LegacyCredentialHandoff Function()? captureLegacyHandoff;
  final Future<void> Function()? cancelPendingOAuth;
  final DateTime Function() _now;
  WebexServiceSession? _session;
  bool _connectionStarted = false;
  AccountContext? _context;
  bool _busy = false, _closed = false;
  // An unbound backup credential awaits recovery. No session owns it yet.
  bool _pendingCredentialRecovery = false;
  bool _reconcileScheduled = false, _transition = false;
  int _epoch = 0;
  List<AccountRecord> get accounts => repository.accounts;
  String? get activeUid => repository.state.activeUid;
  AccountContext? get currentContext => _context;
  bool get busy => _busy;
  bool get pendingCredentialRecovery => _pendingCredentialRecovery;

  Future<T> _operation<T>(Future<T> Function() action) async {
    if (_closed) throw StateError('Account coordinator is closed');
    if (_busy) throw StateError('Account transition already in progress');
    _busy = true;
    notifyListeners();
    var succeeded = false;
    final initialSelectionRevision = repository.state.selectionRevision;
    try {
      final result = await action();
      succeeded = true;
      return result;
    } finally {
      _setTransition(false);
      _busy = false;
      if (!_closed) notifyListeners();
      // Do not turn a failed preflight into an unbounded background retry loop.
      // A newly published selection still needs its one reconciliation (for
      // example legacy handoff followed by a canceled add-account attempt).
      if (succeeded ||
          repository.state.selectionRevision != initialSelectionRevision) {
        _repositoryChanged();
      }
    }
  }

  void _setTransition(bool value) {
    if (_transition == value) return;
    _transition = value;
    logAppDebug(AppDebugEvent.accountTransition,
        value ? AppDebugOutcome.started : AppDebugOutcome.complete);
    onTransition?.call(value);
  }

  void _publish(AccountContext? context) {
    if (!identical(_context, context)) {
      logAppDebug(AppDebugEvent.accountContext,
          context == null ? AppDebugOutcome.inactive : AppDebugOutcome.active);
    }
    _context = context;
    onContext?.call(context);
  }

  void _checkAuthority(bool Function()? canActivate) {
    databaseRecovery?.checkAccess();
    if (_closed || (canActivate != null && !canActivate())) {
      throw StateError('Account activation superseded');
    }
  }

  Future<void> initialize() => _operation(() async {
        await repository.recover();
        databaseRecovery?.checkAccess();
        final migrate = migrateLegacy;
        // A failed handoff may already have staged a canonical record while
        // the legacy credential still exists. Keep the gate until the entire
        // handoff has explicitly succeeded, including credential retirement.
        if (migrate != null) {
          _pendingCredentialRecovery = true;
          _pendingCredentialRecovery = await migrate();
        }
        if (_pendingCredentialRecovery) return;
        final uid = activeUid;
        if (uid != null) await _switch(uid);
      });

  Future<void> addAccount(Token token,
          {String? reauthUid, bool Function()? canActivate}) =>
      _addAccount(token, reauthUid: reauthUid, canActivate: canActivate);

  Future<void> addAppLoginAccount(Token token,
          {required bool Function() canActivate,
          String? reauthUid,
          required WebexServiceSession Function(AccountRecord)
              sessionFactory}) =>
      _addAccount(token,
          reauthUid: reauthUid,
          canActivate: canActivate,
          newSessionFactory: sessionFactory);

  Future<void> _addAccount(Token token,
          {String? reauthUid,
          bool Function()? canActivate,
          WebexServiceSession Function(AccountRecord)? newSessionFactory}) =>
      _operation(() async {
        _checkAuthority(canActivate);
        final handoff =
            _pendingCredentialRecovery ? captureLegacyHandoff?.call() : null;
        if (handoff == null) await _resolveLegacy();
        var ownedSelectionRevision = repository.state.selectionRevision;
        bool authorized() =>
            (canActivate?.call() ?? true) &&
            (handoff?.isCurrent() ?? true) &&
            (handoff == null ||
                repository.state.selectionRevision == ownedSelectionRevision);
        _checkAuthority(authorized);
        final verified = await verifyCandidate(token);
        _checkAuthority(authorized);
        if (!verified.token.expiresIn.isAfter(_now())) {
          throw StateError('Candidate credential is expired');
        }
        if (reauthUid != null) {
          final target = repository.get(reauthUid);
          if (target == null ||
              target.userId != verified.userId ||
              target.webexEnvironment != verified.webexEnvironment) {
            throw StateError('Reauthentication identity does not match');
          }
        }
        try {
          if (handoff != null) {
            await handoff.retire(() => !_closed && authorized());
            _checkAuthority(authorized);
          }
          final record = await repository.upsertVerified(verified,
              requiresAppLoginSecret: newSessionFactory != null,
              canWrite: () => !_closed && authorized());
          _checkAuthority(authorized);
          // Do not cancel the OAuth attempt that authorized this activation.
          await _switch(record.uid,
              canActivate: authorized,
              newSessionFactory: newSessionFactory,
              onSelectionCommitted: (revision) =>
                  ownedSelectionRevision = revision);
        } catch (_) {
          if (handoff != null) {
            _pendingCredentialRecovery =
                await handoff.rollback(ownedSelectionRevision);
          }
          rethrow;
        }
      });

  Future<void> retryPendingCredential() async {
    if (_closed || _busy || !_pendingCredentialRecovery) return;
    await initialize();
  }

  Future<void> switchTo(String uid) => _operation(() async {
        await cancelPendingOAuth?.call();
        await _resolveLegacy();
        await _switch(uid);
      });

  Future<void> _resolveLegacy() async {
    if (!_pendingCredentialRecovery) return;
    if (migrateLegacy == null || await migrateLegacy!()) {
      throw StateError('Legacy account migration is still pending');
    }
    // The hook must finish stopping the legacy session before returning false.
    _pendingCredentialRecovery = false;
  }

  Future<AccountRecord> _prepare(String uid,
      {bool Function()? canActivate}) async {
    _checkAuthority(canActivate);
    var record = repository.get(uid);
    if (record == null ||
        record.token == null ||
        record.authState == AccountAuthState.signInRequired) {
      throw StateError('Account requires sign-in');
    }
    if (record.authState == AccountAuthState.verificationRequired) {
      final revision = record.credentialRevision;
      record = await repository.resumeSavedCredential(uid, revision,
          canWrite: () =>
              !_closed &&
              (canActivate?.call() ?? true) &&
              repository.get(uid)?.credentialRevision == revision);
    }
    _checkAuthority(canActivate);
    return record;
  }

  Future<void> _detach() async {
    _setTransition(true);
    ++_epoch;
    final previous = _session;
    _session = null;
    previous?.revokeAppLoginSecret?.call();
    try {
      _publish(null);
      await awaitUiDisposed?.call();
    } finally {
      await previous?.update(null);
    }
  }

  Future<void> _switch(String uid,
      {bool Function()? canActivate,
      WebexServiceSession Function(AccountRecord)? newSessionFactory,
      void Function(int)? onSelectionCommitted}) async {
    final prepared = await _prepare(uid, canActivate: canActivate);
    final boxes = await storage.open(uid);
    _checkAuthority(canActivate);
    if (newSessionFactory == null &&
        _context?.uid == uid &&
        _context?.account.credentialRevision == prepared.credentialRevision) {
      return;
    }
    final previousUid = _context?.uid;
    final previousSelection = activeUid;
    final previousSelectionRevision = repository.state.selectionRevision;
    var ownedSelectionRevision = previousSelectionRevision;
    Future<void> selectOwned(String? target,
        {bool requireAuthority = false}) async {
      final expected = ownedSelectionRevision;
      final committed = expected + (activeUid == target ? 0 : 1);
      await repository.select(target,
          canWrite: () =>
              !_closed &&
              repository.state.selectionRevision == expected &&
              (!requireAuthority || (canActivate?.call() ?? true)));
      // This is the revision of our commit, never a possibly newer foreign read.
      ownedSelectionRevision = committed;
      onSelectionCommitted?.call(committed);
    }

    try {
      await _detach();
      _checkAuthority(canActivate);
      final latest = repository.get(uid);
      if (latest == null ||
          latest.token == null ||
          latest.authState != AccountAuthState.signedIn ||
          latest.credentialRevision != prepared.credentialRevision) {
        throw StateError('Target account changed during transition');
      }
      await selectOwned(uid, requireAuthority: true);
      _checkAuthority(canActivate);
      await _activate(latest, boxes, newSessionFactory: newSessionFactory);
      _checkAuthority(canActivate);
      await _stabilize();
      _checkAuthority(canActivate);
      _pendingCredentialRecovery = false;
    } catch (_) {
      databaseRecovery?.checkAccess();
      await _session?.update(null);
      _session = null;
      _publish(null);
      if (_closed) rethrow;
      if (repository.state.selectionRevision != ownedSelectionRevision) {
        // A different owner published a newer selection while we awaited I/O.
        // Resume that final selection; never roll its metadata back to ours.
        await _stabilize();
        rethrow;
      }
      // Never reactivate a credential that was signed out concurrently.
      final rollbackUid = previousUid ?? previousSelection;
      final previous = rollbackUid == null ? null : repository.get(rollbackUid);
      try {
        if (previous != null &&
            previous.token != null &&
            previous.authState == AccountAuthState.signedIn) {
          await selectOwned(previous.uid);
          await _activate(previous, await storage.open(previous.uid));
          await _stabilize();
        } else {
          await selectOwned(null);
        }
      } catch (_) {
        await _session?.update(null);
        _session = null;
        _publish(null);
        await selectOwned(null);
      }
      rethrow;
    }
  }

  Future<void> _activate(AccountRecord record, AccountBoxes boxes,
      {WebexServiceSession Function(AccountRecord)? newSessionFactory}) async {
    _checkAuthority(null);
    final session = (newSessionFactory ?? sessionFactory)(record);
    _session = session;
    _connectionStarted = false;
    final api = await session.prepare(record.token!);
    if (_closed) {
      await session.update(null);
      throw StateError('Account coordinator is closed');
    }
    if (api == null) throw StateError('Account activation failed');
    _publish(AccountContext(
        uid: record.uid,
        epoch: _epoch,
        api: api,
        storage: boxes,
        account: record));
  }

  void startActiveConnection(WebexApis api) {
    if (!_closed &&
        !_busy &&
        !_pendingCredentialRecovery &&
        identical(_context?.api, api)) {
      _connectionStarted = true;
      _session?.connect();
    }
  }

  /// Reconcile refreshes/selection changes that arrived while activation awaited.
  Future<void> _stabilize() async {
    while (true) {
      _checkAuthority(null);
      final uid = activeUid;
      var latest = uid == null ? null : repository.get(uid);
      final context = _context;
      if (latest == null || latest.token == null) {
        if (context != null || _session != null) await _detach();
        return;
      }
      if (latest.authState == AccountAuthState.verificationRequired) {
        latest = await _prepare(uid!);
      }
      if (context == null || context.uid != uid) {
        if (_session != null) await _detach();
        final prepared = await _prepare(uid!);
        await _activate(prepared, await storage.open(prepared.uid));
        continue;
      }
      if (context.account.credentialRevision == latest.credentialRevision) {
        return;
      }
      final api = await (_connectionStarted
          ? _session!.update(latest.token)
          : _session!.prepare(latest.token!));
      if (api == null) throw StateError('Account refresh failed');
      _publish(AccountContext(
          uid: latest.uid,
          epoch: context.epoch,
          api: api,
          storage: context.storage,
          account: latest));
    }
  }

  Future<void> signOut(String uid) => _operation(() async {
        await cancelPendingOAuth?.call();
        if (_context?.uid == uid) await _detach();
        await repository.signOut(uid);
        await _stabilize();
      });

  Future<T> runRestore<T>(Future<T> Function() action,
          {bool pendingCredentialRecovery = false}) =>
      _operation(() async {
        await cancelPendingOAuth?.call();
        await _detach();
        try {
          final result = await action();
          _pendingCredentialRecovery = pendingCredentialRecovery;
          if (_pendingCredentialRecovery && migrateLegacy != null) {
            _pendingCredentialRecovery = await migrateLegacy!();
          }
          return result;
        } finally {
          // The restore implementation owns its data rollback. Always resume the
          // final durable selection, never a captured old API or token snapshot.
          await repository.reload();
          if (!_pendingCredentialRecovery) await _stabilize();
        }
      });

  /// Holds account transitions during a coherent export without canceling
  /// OAuth or disconnecting the selected session. Freeze catalog writes inside
  /// [AccountRepository.runExclusive] while reading its account namespaces.
  Future<T> runSnapshot<T>(Future<T> Function() action) => _operation(action);

  void _repositoryChanged() {
    if (_closed || _busy || _pendingCredentialRecovery || _reconcileScheduled) {
      return;
    }
    final selected = activeUid == null ? null : repository.get(activeUid!);
    notifyListeners();
    if (selected?.uid == _context?.uid &&
        selected?.credentialRevision == _context?.account.credentialRevision) {
      return;
    }
    _reconcileScheduled = true;
    scheduleMicrotask(() async {
      _reconcileScheduled = false;
      if (_closed || _busy) return;
      try {
        await _operation(_stabilize);
      } catch (_) {
        // Explicit UI operations surface failures. Background credential events
        // remain scoped and must never become unhandled asynchronous errors.
      }
    });
  }

  Future<void> close() async {
    if (_closed) return;
    _closed = true;
    repository.removeListener(_repositoryChanged);
    ++_epoch;
    try {
      _publish(null);
    } finally {
      try {
        await _session?.update(null);
      } finally {
        _session = null;
        super.dispose();
      }
    }
  }
}
