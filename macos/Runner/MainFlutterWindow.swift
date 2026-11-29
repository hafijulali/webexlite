import Cocoa
import FlutterMacOS

class MainFlutterWindow: NSWindow {
  private var notifications: MacosNotificationBridge?

  override func awakeFromNib() {
    let flutterViewController = FlutterViewController()
    let windowFrame = self.frame
    self.contentViewController = flutterViewController
    self.setFrame(windowFrame, display: true)

    RegisterGeneratedPlugins(registry: flutterViewController)
    notifications = MacosNotificationBridge(messenger: flutterViewController.engine.binaryMessenger)

    super.awakeFromNib()
  }
}
