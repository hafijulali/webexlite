import Cocoa
import FlutterMacOS
import UserNotifications

/// Notifications only; room/account validation stays in the Dart coordinator.
final class MacosNotificationBridge: NSObject, UNUserNotificationCenterDelegate {
  private let channel: FlutterMethodChannel
  private let center = UNUserNotificationCenter.current()
  private var generation = 0
  private var dartReady = false
  private var pendingActions: [[String: Any]] = []

  init(messenger: FlutterBinaryMessenger) {
    channel = FlutterMethodChannel(
      name: "webexlite/macos_notifications", binaryMessenger: messenger)
    super.init()
    center.delegate = self
    channel.setMethodCallHandler { [weak self] call, result in
      guard let self = self else {
        result(FlutterError(code: "unavailable", message: "Notifications unavailable", details: nil))
        return
      }
      self.handle(call, result: result)
    }
  }

  private func handle(_ call: FlutterMethodCall, result: @escaping FlutterResult) {
    switch call.method {
    case "initialize":
      // Dart installs its handler before this handshake. Existing notifications
      // carry durable targets and must survive initialization after cold launch.
      dartReady = true
      result(true)
    case "takePendingActions":
      let captured = pendingActions
      pendingActions.removeAll()
      result(captured)
    case "permission":
      center.getNotificationSettings { settings in
        let status: String
        switch settings.authorizationStatus {
        case .authorized, .provisional: status = "granted"
        case .denied: status = "denied"
        default: status = "notRequested"
        }
        DispatchQueue.main.async { result(status) }
      }
    case "requestPermission":
      center.requestAuthorization(options: [.alert, .sound, .badge]) { granted, error in
        DispatchQueue.main.async {
          if error != nil {
            result(FlutterError(code: "permission", message: "Could not request notifications", details: nil))
          } else {
            result(granted ? "granted" : "denied")
          }
        }
      }
    case "show":
      guard let arguments = call.arguments as? [String: Any],
        let id = arguments["id"] as? String, valid(id),
        let title = arguments["title"] as? String, title.count <= 240,
        let body = arguments["body"] as? String, body.count <= 1000 else {
        result(FlutterError(code: "invalid", message: "Invalid notification", details: nil))
        return
      }
      let epoch = generation
      let content = UNMutableNotificationContent()
      content.title = title
      content.body = body
      content.sound = .default
      content.userInfo = ["token": id]
      if let rawTarget = arguments["target"] {
        guard let target = targetPayload(rawTarget) else {
          result(FlutterError(code: "invalid", message: "Invalid notification target", details: nil))
          return
        }
        content.userInfo["target"] = target
      }
      center.add(UNNotificationRequest(identifier: id, content: content, trigger: nil)) { [weak self] error in
        DispatchQueue.main.async {
          guard let self = self else { result(false); return }
          if epoch != self.generation {
            self.cancel(id)
            result(false)
          } else {
            result(error == nil)
          }
        }
      }
    case "cancel":
      if let id = call.arguments as? String, valid(id) { cancel(id) }
      result(nil)
    case "clear":
      generation += 1
      pendingActions.removeAll()
      center.removeAllPendingNotificationRequests()
      center.removeAllDeliveredNotifications()
      result(nil)
    default:
      result(FlutterMethodNotImplemented)
    }
  }

  private func valid(_ id: String) -> Bool {
    return id.hasPrefix("webexlite.") && id.count <= 128 &&
      id.range(of: "^[a-zA-Z0-9.-]+$", options: .regularExpression) != nil
  }

  // Bound transport data here; Dart performs canonical room/UID/epoch parsing
  // and the account coordinator remains the only navigation authority.
  private func targetPayload(_ value: Any) -> [String: String]? {
    guard let target = value as? [String: String],
      Set(target.keys) == Set(["version", "roomId", "accountUid", "notificationEpoch", "eventId"]),
      target["version"] == "1",
      target["roomId"]?.isEmpty == false,
      target["roomId"]!.count <= 512,
      target["accountUid"]?.count == 36,
      target["eventId"]?.count == 36,
      let epoch = target["notificationEpoch"], !epoch.isEmpty, epoch.count <= 20,
      epoch.range(of: "^[0-9]+$", options: .regularExpression) != nil else { return nil }
    return target
  }

  private func cancel(_ id: String) {
    center.removePendingNotificationRequests(withIdentifiers: [id])
    center.removeDeliveredNotifications(withIdentifiers: [id])
  }

  func userNotificationCenter(_ center: UNUserNotificationCenter,
    didReceive response: UNNotificationResponse,
    withCompletionHandler completionHandler: @escaping () -> Void) {
    guard response.actionIdentifier == UNNotificationDefaultActionIdentifier,
      let token = response.notification.request.content.userInfo["token"] as? String,
      valid(token) else { completionHandler(); return }
    DispatchQueue.main.async { [weak self] in
      guard let self = self else { completionHandler(); return }
      NSApp.activate(ignoringOtherApps: true)
      NSApp.windows.first(where: { $0.contentViewController is FlutterViewController })?
        .makeKeyAndOrderFront(nil)
      self.cancel(token)
      if let rawTarget = response.notification.request.content.userInfo["target"],
        let target = self.targetPayload(rawTarget) {
        let action: [String: Any] = ["id": token, "target": target]
        if self.dartReady {
          self.channel.invokeMethod("clicked", arguments: action)
        } else {
          if self.pendingActions.count == 16 { self.pendingActions.removeFirst() }
          self.pendingActions.append(action)
        }
      } else if response.notification.request.content.userInfo["target"] == nil {
        // Legacy callbacks are meaningful only in the current Dart process.
        if self.dartReady { self.channel.invokeMethod("clicked", arguments: token) }
      }
      completionHandler()
    }
  }

  func userNotificationCenter(_ center: UNUserNotificationCenter,
    willPresent notification: UNNotification,
    withCompletionHandler completionHandler: @escaping (UNNotificationPresentationOptions) -> Void) {
    if #available(macOS 11.0, *) {
      completionHandler([.banner, .list, .sound])
    } else {
      completionHandler([.alert, .sound])
    }
  }
}
