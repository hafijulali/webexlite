import Cocoa
import FlutterMacOS

class MainFlutterWindow: NSWindow {
  private var notifications: MacosNotificationBridge?

  override func awakeFromNib() {
    // Launch consistently instead of restoring a previously small window.
    isRestorable = false
    let flutterViewController = FlutterViewController()
    self.contentViewController = flutterViewController
    setContentSize(NSSize(width: 1280, height: 800))

    if let visibleFrame = (screen ?? NSScreen.main)?.visibleFrame {
      // Clamp the decorated frame, including the title bar, in logical points.
      var initialFrame = frame
      initialFrame.size.width = min(initialFrame.width, visibleFrame.width)
      initialFrame.size.height = min(initialFrame.height, visibleFrame.height)
      initialFrame.origin.x = visibleFrame.midX - initialFrame.width / 2
      initialFrame.origin.y = visibleFrame.midY - initialFrame.height / 2
      setFrame(initialFrame, display: false)
    } else {
      center()
    }

    RegisterGeneratedPlugins(registry: flutterViewController)
    notifications = MacosNotificationBridge(messenger: flutterViewController.engine.binaryMessenger)

    super.awakeFromNib()
  }
}
