import BackgroundTasks
import Flutter
import IosAwnCore
import LocalAuthentication
import Security
import UIKit
import UserNotifications

struct AppleAlertLease: Codable {
  let uid: String
  let epoch: Int
  let person: String
  let access: String
  let expiry: Int64
  let enabled: Bool
  let rooms: [String: Bool]

  var principal: String { "\(uid)/\(epoch)/" }
  var optedIn: Bool { enabled || rooms.values.contains(true) }

  func usable(at now: Int64) -> Bool {
    optedIn && !access.isEmpty && expiry > now
  }

  var fields: [String: Any] {
    ["uid": uid, "epoch": epoch, "person": person, "access": access,
     "expiry": expiry, "enabled": enabled, "rooms": rooms]
  }
}

struct AppleAlertState: Codable {
  var principal: String?
  var scope = UUID().uuidString
  var since: Int64 = 0
  var cursor: String?
  var deferUntil: Int64 = 0
  var lastCompleted: Int64?
  var retries = 0
  var nextID = 1_500_000_000
  var ledger: [String: Int64] = [:]
  var backgroundIDs: [Int] = []

  // Native state stores durable reservations before asking Notification Center
  // to submit. A crash in that gap sacrifices the alert and prevents replay.
  mutating func reserve(_ key: String, now: Int64) -> Int {
    if ledger[key] != nil { return 0 }
    if ledger.count >= 4096 { ledger = ledger.filter { $0.value >= since } }
    guard ledger.count < 4096, nextID < 2_147_483_647 else { return -1 }
    ledger[key] = now
    nextID += 1
    return nextID
  }

  mutating func replacePrincipal(_ next: String?, now: Int64) {
    if principal != next {
      cursor = nil
      since = now
      deferUntil = 0
      lastCompleted = nil
      retries = 0
      ledger.removeAll()
      backgroundIDs.removeAll()
    }
    principal = next
    scope = UUID().uuidString
  }
}

private enum AppleAlertVault {
  struct Record: Codable {
    let scope: String
    let lease: AppleAlertLease
  }

  static var key: [String: Any] {
    [kSecClass as String: kSecClassGenericPassword,
     kSecAttrService as String: "dev.hafijul.webexlite.message-alerts.ios.v1",
     kSecAttrAccount as String: "lease"]
  }

  static func read(scope: String) -> AppleAlertLease? {
    var query = key
    query[kSecReturnData as String] = true
    query[kSecMatchLimit as String] = kSecMatchLimitOne
    let authentication = LAContext()
    authentication.interactionNotAllowed = true
    query[kSecUseAuthenticationContext as String] = authentication
    var raw: CFTypeRef?
    let status = SecItemCopyMatching(query as CFDictionary, &raw)
    guard status == errSecSuccess, let data = raw as? Data,
          let value = try? JSONDecoder().decode(Record.self, from: data),
          value.scope == scope else { return nil }
    return value.lease
  }

  static func clear() {
    SecItemDelete(key as CFDictionary)
  }

  static func publish(_ lease: AppleAlertLease, scope: String) -> Bool {
    guard let data = try? JSONEncoder().encode(Record(scope: scope, lease: lease)) else {
      return false
    }
    let update = [kSecValueData as String: data]
    let status = SecItemUpdate(key as CFDictionary, update as CFDictionary)
    if status == errSecSuccess { return true }
    guard status == errSecItemNotFound else { return false }
    var item = key
    item[kSecValueData as String] = data
    item[kSecAttrAccessible as String] = kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly
    return SecItemAdd(item as CFDictionary, nil) == errSecSuccess
  }
}

private enum AppleAlertStore {
  private static func location() throws -> URL {
    var directory = try FileManager.default.url(
      for: .applicationSupportDirectory, in: .userDomainMask,
      appropriateFor: nil, create: false
    ).appendingPathComponent("MessageAlertsV1", isDirectory: true)
    try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    var options = URLResourceValues()
    options.isExcludedFromBackup = true
    try directory.setResourceValues(options)
    return directory.appendingPathComponent("state.json")
  }

  static func workerActivity(_ outcome: String, reason: String, started: TimeInterval) {
    // BGAppRefresh and its Flutter channel callbacks run on the main queue.
    // The atomic replacement lets the app read a complete snapshot.
    do {
      let file = try location().deletingLastPathComponent()
        .appendingPathComponent("notification-worker-native.tsv")
      let reader = try? FileHandle(forReadingFrom: file)
      defer { try? reader?.close() }
      let bytes = try reader?.read(upToCount: 32_769) ?? Data()
      let records = bytes.count <= 32_768 ?
        String(decoding: bytes, as: UTF8.self).split(separator: "\n").suffix(255) :
        []
      let date = Int64(Date().timeIntervalSince1970 * 1000)
      let elapsed = outcome == "start" ? 0 :
        Int64(max(0, ProcessInfo.processInfo.systemUptime - started) * 1000)
      let line = "\(date)\tUTC\tios_app_refresh\tscheduler\t\(outcome)\t\(elapsed)\t\(reason)"
      let text = (records.map(String.init) + [line]).joined(separator: "\n") + "\n"
      try Data(text.utf8).write(
        to: file, options: [.atomic, .completeFileProtectionUntilFirstUserAuthentication]
      )
    } catch {
      // Optional diagnostics cannot prevent a background task from completing.
    }
  }

  static func load() -> AppleAlertState? {
    do {
      return try JSONDecoder().decode(AppleAlertState.self, from: Data(contentsOf: location()))
    } catch let error as CocoaError where error.code == .fileReadNoSuchFile {
      return AppleAlertState()
    } catch {
      return nil
    }
  }

  static func save(_ state: AppleAlertState) -> Bool {
    do {
      try JSONEncoder().encode(state).write(
        to: location(), options: [.atomic, .completeFileProtectionUntilFirstUserAuthentication]
      )
      return true
    } catch {
      return false
    }
  }
}

final class AppleMessageAlerts {
  static let identifier = "dev.hafijul.webexlite.message-alerts"
  private static let uiName = "webexlite/apple_message_alert_ui_v1"
  private static let runName = "webexlite/apple_message_alert_run_v1"
  private static let messagesChannel = "basic_channel"

  private final class Run {
    let task: BGAppRefreshTask
    let scope: String
    let deadline = ProcessInfo.processInfo.systemUptime + 23
    let started: TimeInterval
    var activityResult: String?
    var engine: FlutterEngine?
    var channel: FlutterMethodChannel?

    init(_ task: BGAppRefreshTask, scope: String, started: TimeInterval) {
      self.started = started
      self.task = task
      self.scope = scope
    }

    var remaining: Int {
      Int(max(0, deadline - ProcessInfo.processInfo.systemUptime) * 1000)
    }
  }

  private let center = UNUserNotificationCenter.current()
  private var ui: FlutterMethodChannel?
  private var run: Run?
  private var publication = UUID()
  private var foregroundPrincipal: String?
  private var registered = false
  private var storeFailed = false
  private var foregroundObserver: NSObjectProtocol?

  private var now: Int64 { Int64(Date().timeIntervalSince1970 * 1000) }

  func register() {
    registered = BGTaskScheduler.shared.register(
      forTaskWithIdentifier: Self.identifier, using: .main
    ) { [weak self] task in
      guard let self, let refresh = task as? BGAppRefreshTask else {
        task.setTaskCompleted(success: false)
        return
      }
      self.launch(refresh)
    }
    foregroundObserver = NotificationCenter.default.addObserver(
      forName: UIApplication.willEnterForegroundNotification, object: nil, queue: .main
    ) { [weak self] _ in
      guard let self, let run = self.run else { return }
      self.end(run, result: "stopped", reschedule: true)
    }
  }

  func attach(to messenger: FlutterBinaryMessenger) {
    let channel = FlutterMethodChannel(name: Self.uiName, binaryMessenger: messenger)
    ui = channel
    channel.setMethodCallHandler { [weak self] call, reply in
      guard let self else { return reply(nil) }
      switch call.method {
      case "publish":
        self.publish(call.arguments)
        reply(nil)
      case "reserve", "rememberVisible":
        guard let key = call.arguments as? String,
              let id = Self.foregroundReservation(
                key, activePrincipal: self.foregroundPrincipal, now: self.now,
                load: AppleAlertStore.load, save: AppleAlertStore.save
              ) else {
          return reply(nil)
        }
        if id < 0 {
          // A failed durable reservation makes background delivery ineligible.
          // Keep foreground banners available through the existing plugin.
          self.storeFailed = true
          AppleAlertVault.clear()
          BGTaskScheduler.shared.cancel(taskRequestWithIdentifier: Self.identifier)
          return reply(nil)
        }
        reply(id)
      default:
        reply(FlutterMethodNotImplemented)
      }
    }
  }

  // The foreground owner supplies the current UID and login epoch. Its ledger
  // authority is independent of the headless credential and scheduler.
  static func foregroundReservation(
    _ key: String, activePrincipal: String?, now: Int64,
    load: () -> AppleAlertState?, save: (AppleAlertState) -> Bool
  ) -> Int? {
    guard let activePrincipal, validKey(key, principal: activePrincipal),
          var state = load(), state.principal == activePrincipal else { return nil }
    let id = state.reserve(key, now: now)
    return id > 0 && !save(state) ? -1 : id
  }

  private func canRefresh(_ lease: AppleAlertLease?) -> Bool {
    guard registered, !storeFailed, let lease, lease.usable(at: now) else {
      return false
    }
    return UIApplication.shared.backgroundRefreshStatus == .available
  }

  private func permission(_ reply: @escaping (Bool) -> Void) {
    center.getNotificationSettings { settings in
      DispatchQueue.main.async {
        let channel = ChannelManager.shared.getChannelByKey(channelKey: Self.messagesChannel)
        let granted = settings.authorizationStatus == .authorized ||
          settings.authorizationStatus == .provisional
        reply(granted && (channel.map {
          ChannelManager.shared.isNotificationChannelActive(channel: $0)
        } ?? false))
      }
    }
  }

  private func publish(_ raw: Any?) {
    publication = UUID()
    let revision = publication
    if let run { end(run, result: "stopped", reschedule: false) }
    BGTaskScheduler.shared.cancel(taskRequestWithIdentifier: Self.identifier)

    let next = (raw as? [String: Any]).flatMap { values -> AppleAlertLease? in
      guard let data = try? JSONSerialization.data(withJSONObject: values),
            let lease = try? JSONDecoder().decode(AppleAlertLease.self, from: data),
            lease.optedIn, lease.epoch >= 0,
            UUID(uuidString: lease.uid) != nil else { return nil }
      return lease
    }
    foregroundPrincipal = next?.principal

    guard var state = AppleAlertStore.load() else {
      AppleAlertVault.clear()
      storeFailed = true
      return
    }
    let previous = AppleAlertVault.read(scope: state.scope)
    if next?.principal != previous?.principal || next?.rooms != previous?.rooms ||
        next?.enabled != previous?.enabled {
      withdraw(state.backgroundIDs)
      state.backgroundIDs.removeAll()
    }
    state.replacePrincipal(foregroundPrincipal, now: now)
    storeFailed = !AppleAlertStore.save(state)
    AppleAlertVault.clear()
    guard let next, canRefresh(next) else { return }
    let scope = state.scope
    permission { [weak self] allowed in
      guard let self, self.publication == revision else { return }
      if allowed && self.canRefresh(next) && AppleAlertVault.publish(next, scope: scope) {
        self.schedule()
      } else if var current = AppleAlertStore.load(), current.scope == scope {
        self.withdraw(current.backgroundIDs)
        current.backgroundIDs.removeAll()
        self.storeFailed = !AppleAlertStore.save(current)
      }
    }
  }

  private func schedule() {
    guard let state = AppleAlertStore.load(),
          let lease = AppleAlertVault.read(scope: state.scope), canRefresh(lease) else {
      return
    }
    let earliest = max(now + 900_000, state.deferUntil)
    guard earliest < lease.expiry else { return }
    let request = BGAppRefreshTaskRequest(identifier: Self.identifier)
    request.earliestBeginDate = Date(timeIntervalSince1970: Double(earliest) / 1000)
    try? BGTaskScheduler.shared.submit(request)
  }

  private func launch(_ task: BGAppRefreshTask) {
    let started = ProcessInfo.processInfo.systemUptime
    AppleAlertStore.workerActivity("start", reason: "invoked", started: started)
    guard run == nil else {
      AppleAlertStore.workerActivity("skip", reason: "scan_busy", started: started)
      task.setTaskCompleted(success: true)
      return
    }
    let state = AppleAlertStore.load()
    let lease = state.flatMap { AppleAlertVault.read(scope: $0.scope) }
    guard let snapshot = state, canRefresh(lease) else {
      let reason: String
      if state?.principal == nil {
        reason = "account_unavailable"
      } else if lease?.optedIn == false ||
          UIApplication.shared.backgroundRefreshStatus != .available {
        reason = "alerts_disabled"
      } else {
        reason = "lease_unavailable"
      }
      AppleAlertStore.workerActivity("skip", reason: reason, started: started)
      task.setTaskCompleted(success: true)
      return
    }
    let current = Run(task, scope: snapshot.scope, started: started)
    run = current
    task.expirationHandler = { [weak self, weak current] in
      DispatchQueue.main.async {
        guard let self, let current else { return }
        self.end(current, result: "retry", reschedule: true, activity: "timeout:platform_timeout")
      }
    }
    DispatchQueue.main.asyncAfter(deadline: .now() + .milliseconds(current.remaining)) {
      [weak self, weak current] in
      guard let self, let current else { return }
      self.end(current, result: "retry", reschedule: true, activity: "timeout:worker_timeout")
    }

    permission { [weak self, weak current] allowed in
      guard let self, let current, self.run === current else { return }
      guard allowed else {
        self.end(current, result: "stopped", reschedule: false, activity: "skip:permission_denied")
        return
      }
      guard self.authorized(current) != nil, snapshot.deferUntil <= self.now else {
        self.end(current, result: "stopped", reschedule: true)
        return
      }
      // Leave an eligible successor queued if the OS reclaims this process
      // before Dart reports its outcome.
      self.schedule()
      let engine = FlutterEngine(name: "WebexLiteMessageAlerts", project: nil,
                                 allowHeadlessExecution: true)
      current.engine = engine
      guard engine.run(withEntrypoint: "appleMessageAlertWorker") else {
        self.end(current, result: "retry", reschedule: true, activity: "failure:engine_failed")
        return
      }
      let channel = FlutterMethodChannel(name: Self.runName, binaryMessenger: engine.binaryMessenger)
      current.channel = channel
      channel.setMethodCallHandler { [weak self, weak current] call, reply in
        guard let self, let current else { return reply(nil) }
        self.handle(call, reply: reply, run: current)
      }
    }
  }

  private func authorized(_ current: Run) -> (AppleAlertState, AppleAlertLease)? {
    guard run === current, current.remaining > 0,
          UIApplication.shared.applicationState == .background,
          let state = AppleAlertStore.load(), state.scope == current.scope,
          let lease = AppleAlertVault.read(scope: state.scope), lease.principal == state.principal,
          canRefresh(lease) else { return nil }
    return (state, lease)
  }

  private func handle(_ call: FlutterMethodCall, reply: @escaping FlutterResult, run current: Run) {
    if call.method == "finish" {
      reply(nil)
      let outcome = call.arguments as? String
      if self.run === current && outcome == "stopped" {
        BGTaskScheduler.shared.cancel(taskRequestWithIdentifier: Self.identifier)
      }
      end(current, result: outcome ?? "retry", reschedule: outcome != "stopped")
      return
    }
    if call.method == "remaining" { return reply(current.remaining) }
    if call.method == "activity" {
      if run === current, let code = call.arguments as? String,
         Self.scanActivityCodes.contains(code) {
        current.activityResult = code
      }
      return reply(nil)
    }
    permission { [weak self, weak current] allowed in
      guard let self, let current else { return reply(nil) }
      guard allowed, let (snapshot, lease) = self.authorized(current) else {
        reply(nil)
        self.end(current, result: "stopped", reschedule: false)
        return
      }
      var state = snapshot
      switch call.method {
      case "start":
        var fields: [String: Any] = ["scope": state.scope, "since": state.since,
                                     "deferUntil": state.deferUntil,
                                     "lastCompleted": state.lastCompleted ?? 0]
        fields["cursor"] = state.cursor
        reply(fields)
      case "readLease":
        reply((call.arguments as? String) == current.scope ? lease.fields : nil)
      case "valid":
        reply(true)
      case "checkpoint":
        guard let input = call.arguments as? [String: Any],
              let since = input["since"] as? Int64, since >= state.since,
              since <= self.now else { return reply(false) }
        let cursor = input["cursor"] as? String
        if cursor == nil, state.cursor != nil, since > state.since {
          state.lastCompleted = self.now
        }
        state.since = since
        state.cursor = cursor
        reply(AppleAlertStore.save(state))
      case "defer":
        if let until = call.arguments as? Int64 {
          state.deferUntil = max(state.deferUntil, until)
          _ = AppleAlertStore.save(state)
        }
        reply(nil)
      case "post":
        self.post(call.arguments, reply: reply, run: current, state: state, lease: lease)
      default:
        reply(FlutterMethodNotImplemented)
      }
    }
  }

  static func validKey(_ key: String, principal: String) -> Bool {
    let parts = key.split(separator: "/", omittingEmptySubsequences: false)
    return parts.count == 4 && key.hasPrefix(principal) &&
      parts.suffix(2).allSatisfy { $0 == $0.lowercased() && UUID(uuidString: String($0)) != nil }
  }

  static func validTap(_ tap: [String: String], for lease: AppleAlertLease, key: String) -> Bool {
    let keyParts: [Substring] = key.split(separator: "/")
    guard tap.count == 5, tap["version"] == "1",
          keyParts.count == 4,
          tap["accountUid"] == lease.uid, tap["notificationEpoch"] == String(lease.epoch),
          let event = tap["eventId"], UUID(uuidString: event) != nil,
          let room = tap["roomId"], room.count <= 512 else { return false }
    var encoded = room.replacingOccurrences(of: "-", with: "+")
      .replacingOccurrences(of: "_", with: "/")
    encoded += String(repeating: "=", count: (4 - encoded.count % 4) % 4)
    guard let bytes = Data(base64Encoded: encoded),
          let uri = String(data: bytes, encoding: .utf8),
          uri.range(of: "^ciscospark://[A-Za-z][A-Za-z0-9_-]{0,30}(:[A-Za-z0-9_-]{1,31}){0,2}/ROOM/[0-9a-fA-F-]{36}$",
                    options: .regularExpression) != nil else { return false }
    return uri.split(separator: "/").last?.lowercased() == String(keyParts[2])
  }

  private func post(_ raw: Any?, reply: @escaping FlutterResult, run current: Run,
                    state: AppleAlertState, lease: AppleAlertLease) {
    guard let input = raw as? [String: Any], let key = input["key"] as? String,
          let tap = input["tap"] as? [String: String],
          Self.validKey(key, principal: lease.principal), Self.validTap(tap, for: lease, key: key),
          let room = tap["roomId"], lease.rooms[room] ?? lease.enabled else {
      return reply("rejected")
    }

    var next = state
    let id = next.reserve(key, now: now)
    if id == 0 { return reply("handled") }
    guard id > 0 else { return reply("rejected") }
    next.backgroundIDs.append(id)
    if next.backgroundIDs.count > 128 { next.backgroundIDs.removeFirst() }
    guard AppleAlertStore.save(next) else { return reply("rejected") }

    let request = Self.notification(id: id, tap: tap, body: input["body"] as? String,
      title: input["title"] as? String)
    guard run === current, current.remaining > 0, now < lease.expiry else {
      return reply("rejected")
    }
    center.add(request) { [weak self, weak current] error in
      DispatchQueue.main.async {
        guard let self else { return reply("rejected") }
        guard let current, self.authorized(current) != nil else {
          self.withdraw([id])
          return reply("rejected")
        }
        reply(error == nil ? "posted" : "rejected")
      }
    }
  }

  static func notification(id: Int, tap: [String: String], body: String?, title: String? = nil) -> UNNotificationRequest {
    let preview = body?.trimmingCharacters(in: .whitespacesAndNewlines)
    let resolvedBody = preview.flatMap { $0.isEmpty ? nil : $0 } ?? "Message content unavailable"
    let cleanTitle = title?.trimmingCharacters(in: .whitespacesAndNewlines)
    let room = cleanTitle.flatMap { $0.isEmpty ? nil : $0 } ?? "WebexLite"
    let model = NotificationModel()
    let message = NotificationContentModel()
    message.id = id
    message.channelKey = Self.messagesChannel
    message.title = room
    message.body = resolvedBody
    message.payload = tap.mapValues { Optional($0) }
    message.createdSource = .Local
    message.createdLifeCycle = .Background
    model.content = message
    let content = UNMutableNotificationContent()
    content.title = room
    content.body = resolvedBody
    content.sound = .default
    NotificationBuilder.newInstance().setUserInfoContent(
      notificationModel: model, requiredActions: "", content: content
    )
    return UNNotificationRequest(identifier: String(id), content: content, trigger: nil)
  }

  private func withdraw(_ ids: [Int]) {
    let keys = ids.map(String.init)
    center.removePendingNotificationRequests(withIdentifiers: keys)
    center.removeDeliveredNotifications(withIdentifiers: keys)
  }

  private static let scanActivityCodes: Set<String> = [
    "complete:scan_complete", "complete:continuation",
    "skip:authority_unavailable", "skip:server_defer", "skip:poll_interval",
    "skip:lease_unavailable", "skip:invalid_identity", "skip:authorization_rejected",
    "retry:rate_limited", "retry:transport", "timeout:scan_timeout",
    "timeout:request_timeout", "failure:scan_failed",
  ]

  private func end(_ current: Run, result: String, reschedule: Bool, activity: String? = nil) {
    guard run === current else { return }
    let code = activity ?? current.activityResult ?? (
      result == "stopped" ? "skip:authority_unavailable" :
        result == "completed" ? "complete:worker_result" : "retry:worker_result"
    )
    let fields = code.split(separator: ":")
    AppleAlertStore.workerActivity(String(fields[0]), reason: String(fields[1]), started: current.started)
    run = nil
    current.task.expirationHandler = nil
    if !reschedule {
      BGTaskScheduler.shared.cancel(taskRequestWithIdentifier: Self.identifier)
    }
    current.channel?.invokeMethod("cancel", arguments: nil)
    current.channel?.setMethodCallHandler(nil)
    DispatchQueue.main.async { current.engine?.destroyContext() }
    current.task.setTaskCompleted(success: result != "retry")
    guard reschedule, var state = AppleAlertStore.load(), state.scope == current.scope else {
      return
    }
    if result == "retry" {
      state.retries = min(state.retries + 1, 5)
      state.deferUntil = max(state.deferUntil, now + Int64(900_000 << state.retries))
    } else if result == "completed" {
      state.retries = 0
    }
    guard AppleAlertStore.save(state) else { return }
    let revision = publication
    permission { [weak self] allowed in
      guard let self, allowed, self.publication == revision else { return }
      self.schedule()
    }
  }
}
