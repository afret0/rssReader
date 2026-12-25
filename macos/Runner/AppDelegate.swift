import Cocoa
import FlutterMacOS
import desktop_multi_window

@main
class AppDelegate: FlutterAppDelegate {
  private weak var videoWindow: NSWindow?
  private var videoChannel: FlutterMethodChannel?
  private var backgroundActivity: NSObjectProtocol?

  override func applicationDidFinishLaunching(_ notification: Notification) {
    backgroundActivity = ProcessInfo.processInfo.beginActivity(
      options: .userInitiatedAllowingIdleSystemSleep,
      reason: "后台同步与更新下载需保持运行, 禁用 App Nap")
    FlutterMultiWindowPlugin.setOnWindowCreatedCallback { controller in
      RegisterGeneratedPlugins(registry: controller)
    }
    if let controller = mainWindow()?.contentViewController as? FlutterViewController {
      let channel = FlutterMethodChannel(
        name: "rssreader/video_window_native",
        binaryMessenger: controller.engine.binaryMessenger)
      channel.setMethodCallHandler { [weak self] call, result in
        guard let self = self else {
          result(nil)
          return
        }
        switch call.method {
        case "configure":
          self.configureVideoWindow(call.arguments as? [String: Any] ?? [:])
          result(nil)
        case "close":
          self.videoWindow?.close()
          self.videoWindow = nil
          result(nil)
        default:
          result(FlutterMethodNotImplemented)
        }
      }
      videoChannel = channel
    }
    if let main = mainWindow() {
      NotificationCenter.default.addObserver(
        forName: NSWindow.willCloseNotification, object: main, queue: .main
      ) { [weak self] _ in
        self?.videoWindow?.close()
        self?.videoWindow = nil
      }
    }
    super.applicationDidFinishLaunching(notification)
  }

  override func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool {
    return true
  }

  override func applicationSupportsSecureRestorableState(_ app: NSApplication) -> Bool {
    return true
  }

  private func mainWindow() -> NSWindow? {
    return NSApp.windows.first(where: {
      $0.contentViewController is FlutterViewController && $0 !== videoWindow
    })
  }

  private func findVideoWindow() -> NSWindow? {
    if let tracked = videoWindow { return tracked }
    let main = mainWindow()
    return NSApp.windows.first(where: {
      $0.contentViewController is FlutterViewController && $0 !== main
    })
  }

  private func configureVideoWindow(_ args: [String: Any]) {
    let main = mainWindow()
    let newest = NSApp.windows.last(where: {
      $0.contentViewController is FlutterViewController && $0 !== main
    })
    guard let window = newest ?? findVideoWindow() else { return }
    videoWindow = window
    window.isRestorable = false
    if let title = args["title"] as? String { window.title = title }
    window.minSize = NSSize(width: 320, height: 240)
    if let width = (args["width"] as? NSNumber)?.doubleValue,
      let height = (args["height"] as? NSNumber)?.doubleValue {
      applyVideoSize(window, width: width, height: height)
    }
    if !window.isVisible {
      window.orderOut(nil)
      main?.makeKeyAndOrderFront(nil)
    }
  }

  private func applyVideoSize(_ window: NSWindow, width: Double, height: Double) {
    var content = NSSize(width: width, height: height)
    let visible = (window.screen ?? NSScreen.main)?.visibleFrame
    if let visible = visible {
      let frameHeight = NSWindow.frameRect(
        forContentRect: NSRect(origin: .zero, size: content),
        styleMask: window.styleMask
      ).height
      let chromeHeight = frameHeight - content.height
      content.width = min(content.width, visible.width)
      content.height = min(content.height, max(visible.height - chromeHeight, 1))
    }
    var frame = NSWindow.frameRect(
      forContentRect: NSRect(origin: .zero, size: content),
      styleMask: window.styleMask)
    if let visible = visible {
      frame.origin = NSPoint(
        x: visible.midX - frame.width / 2, y: visible.midY - frame.height / 2)
    } else {
      frame.origin = window.frame.origin
    }
    window.setFrame(frame, display: true)
    if visible == nil { window.center() }
  }
}
