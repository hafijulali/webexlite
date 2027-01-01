import 'dart:async';
import 'dart:convert';
import 'dart:io' show FileSystemException;

import 'package:flutter/foundation.dart' show kIsWeb;

import 'package:packer/logging/file_logger.dart';

import 'app_file_logger.dart';

AppFileLogger? _appLogger;
bool Function()? _debugEnabled;
final _lastAndroidNotificationLog = <String, String>{};

Future<FileLogger> createAppLogger(
    {required bool Function() debugEnabled}) async {
  final logger = AppFileLogger(debugEnabled: debugEnabled);
  await logger.log('Application logging ready', source: 'Logging');
  _appLogger = logger;
  _debugEnabled = debugEnabled;
  _lastAndroidNotificationLog.clear();
  return logger;
}

void recordForegroundAlertWorker(
  String outcome,
  String reason, [
  Stopwatch? clock,
]) =>
    _appLogger?.recordForeground(outcome, reason, clock);

enum AppDebugEvent {
  startupStorage,
  startupSession,
  accountTransition,
  accountContext,
  apiPeople,
  apiRooms,
  apiMemberships,
  apiMessages,
  apiTeams,
  apiOther,
  personCache,
  teamsCache,
  inboxCache,
  messageCache,
  personSearchLookup,
  personSearchDirectRoom,
  personSearchRoute,
  messageSend,
  messageSendConfirmation,
  messageSendAccount,
  messageSendTarget,
  messageSendPayload,
  messageSendStoredClear,
  messageSendFieldClear,
  messageDraftHydrate,
  messageDraftWatchAfterClear,
  messageDraftInputAfterClear,
  notificationDelivery,
  attachmentImage,
}

enum AppDebugOutcome {
  started,
  complete,
  failed,
  cancelled,
  unavailable,
  stale,
  active,
  inactive,
  hit,
  fetch,
  refresh,
  submitted,
  suppressed,
  denied,
  unsupported,
  permissionRequired,
  matched,
  different,
  skipped,
}

bool get appDebugLoggingEnabled => _debugEnabled?.call() ?? false;

/// The event vocabulary is fixed. No caller-supplied text or object reaches
/// the file or console sink.
void logAppDebug(AppDebugEvent event, AppDebugOutcome outcome,
    {Stopwatch? clock, int? httpStatus}) {
  final logger = _appLogger;
  if (logger == null || !appDebugLoggingEnabled) return;
  final elapsed =
      clock == null ? '' : ' elapsedMs=${clock.elapsedMilliseconds}';
  final status = httpStatus != null && httpStatus >= 100 && httpStatus <= 599
      ? ' status=$httpStatus'
      : '';
  unawaited(logger
      .debug('${event.name} outcome=${outcome.name}$elapsed$status',
          source: 'WebexLite')
      .catchError((Object _) {}));
}

void logWebexRestSummary(String diagnostic) {
  final logger = _appLogger;
  if (logger == null || !appDebugLoggingEnabled) return;
  unawaited(
      logger.debug(diagnostic, source: 'WebexREST').catchError((Object _) {}));
}

// Packer's native writer appends. Bound only the additional response records.
const _responseLineBytes = 2048;
const _responseFileBytes = 2 * 1024 * 1024;
final _responseBudgets = Expando<({Stopwatch interval, int attempts})>();

bool logAppDebugMessageResponse(String? Function() buildLine) {
  final logger = _appLogger;
  if (logger == null || !appDebugLoggingEnabled) return false;

  final budget = _responseBudgets[logger];
  if (budget != null &&
      (budget.attempts >= 32 || budget.interval.elapsedMilliseconds < 1000)) {
    return false;
  }
  _responseBudgets[logger] = (
    interval: Stopwatch()..start(),
    attempts: (budget?.attempts ?? 0) + 1,
  );
  try {
    if (!kIsWeb &&
        logger.activeLogBytes + _responseLineBytes > _responseFileBytes) {
      return false;
    }
  } on FileSystemException {
    return false;
  }

  final line = buildLine();
  // Include room for the existing printer's timestamp, level and source.
  if (line == null ||
      utf8.encode(line).length + 64 > _responseLineBytes ||
      !appDebugLoggingEnabled) {
    return false;
  }
  unawaited(logger.debug(line, source: 'WebexLite').catchError((Object _) {}));
  return true;
}

const _notificationCodes = {
  'allowed',
  'blocked',
  'missing',
  'legacy',
  'ready',
  'unknown',
  'account_unavailable',
  'account_authority_suspended',
  'account_context_mismatch',
  'account_context_missing',
  'account_services_unavailable',
  'account_token_missing',
  'account_transition',
  'legacy_migration_pending',
  'legacy_migration_failed',
  'legacy_session',
  'no_active_account',
  'restore_recovery_required',
  'awaiting_enrollment',
  'preferences_unavailable',
  'alerts_disabled',
  'startup_suspended',
  'lease_unavailable',
  'lease_expired',
  'lease_rejected',
  'lease_write_failed',
  'lease_clear_failed',
  'authority_pause_failed',
  'authority_disable_failed',
  'authority_activate_failed',
  'scope_changed',
  'state_write_failed',
  'not_scheduled',
  'not_checked',
  'registered',
  'scheduler_unavailable',
  'scheduler_failed',
  'scheduler_check_failed',
  'schedule_bridge_failed',
  'app_blocked',
  'messages_unavailable',
  'messages_missing',
  'messages_blocked',
  'background_blocked',
  'dismissed',
  'already_visible',
  'inactive',
  'starting',
  'active',
  'launch_failed',
  'not_visible',
  'submitted',
  'deduplicated',
  'failed',
  'denied',
  'unsupported',
  'permissionRequired',
  'permission_dismissed',
  'permission_request_failed',
  'settings_unavailable',
  'enable_prepare_failed',
  'enable_bridge_failed',
  'messages_registration_failed',
};

const _notificationEvents = {
  'enable',
  'settings_return',
  'service',
  'registration',
  'schedule',
  'messages',
  'test',
  'enrollment',
};

/// Accepts only predefined events and statuses. Native messages may contain arbitrary
/// objects, so neither bridge data nor exception text is written verbatim.
void logAndroidNotification(String event, Map<Object?, Object?> fields) {
  final logger = _appLogger;
  if (logger == null || !_notificationEvents.contains(event)) return;
  final text = <String>[];
  final codes = <String>{};
  for (final key in [
    'result',
    'job',
    'card',
    'app',
    'messages',
    'background'
  ]) {
    if (!fields.containsKey(key)) continue;
    final raw = fields[key];
    final value =
        raw is String && _notificationCodes.contains(raw) ? raw : 'unknown';
    text.add('$key=$value');
    codes.add(value);
  }
  final details = text.join(' ');
  final guidance = switch (codes) {
    _
        when codes.contains('lease_expired') ||
            codes.contains('account_unavailable') =>
      'Open the active account.',
    _
        when codes.contains('legacy_session') ||
            codes.contains('legacy_migration_pending') =>
      'Background alerts require a verified active account.',
    _ when codes.contains('restore_recovery_required') =>
      'Complete database recovery before enabling background alerts.',
    _ when codes.contains('alerts_disabled') =>
      'Check chat notification preferences.',
    _ when codes.contains('preferences_unavailable') =>
      'Reopen the active account and check its chat notification preferences.',
    _
        when codes.contains('app_blocked') ||
            codes.contains('background_blocked') ||
            codes.contains('messages_blocked') ||
            codes.contains('messages_unavailable') ||
            codes.contains('messages_missing') =>
      'Check Android notification permissions and categories.',
    _ when codes.contains('dismissed') =>
      'Tap Enable notifications to restore the status card.',
    _ when codes.contains('registered') =>
      'WorkManager accepted the job. Delivery is separate.',
    _ when codes.contains('deduplicated') =>
      'Already handled. No new submission.',
    _ when codes.contains('submitted') =>
      'Submitted to Android. Display is separate.',
    _
        when codes.contains('ready') ||
            codes.contains('awaiting_enrollment') ||
            codes.contains('starting') ||
            codes.contains('active') =>
      '',
    _ => 'Retry with Enable notifications and check View Logs.',
  };
  if (event == 'schedule' || event == 'messages') {
    if (_lastAndroidNotificationLog[event] == details) return;
    _lastAndroidNotificationLog[event] = details;
  }
  unawaited(logger
      .log(
        '$event $details${guidance.isEmpty ? '' : '. $guidance'}',
        source: 'Android notifications',
      )
      .catchError((Object _) {}));
}
