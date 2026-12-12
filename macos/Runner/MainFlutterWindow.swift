import Cocoa
import FlutterMacOS

class MainFlutterWindow: NSWindow {
  private var menuBarController: RunnerMenuBarController?
  private var layoutChannel: FlutterMethodChannel?
  private var colorObserver: NSObjectProtocol?

  var isMenuBarVisible: Bool { menuBarController?.hasVisibleStatusItem == true }

  func showMainWindow() { menuBarController?.showWindow() }

  override func awakeFromNib() {
    isReleasedWhenClosed = false
    let flutterViewController = FlutterViewController()
    let windowFrame = self.frame
    self.contentViewController = flutterViewController
    self.setFrame(windowFrame, display: true)

    RegisterGeneratedPlugins(registry: flutterViewController)
    menuBarController = RunnerMenuBarController(
      messenger: flutterViewController.engine.binaryMessenger,
      window: self
    )
    configureDesktopLayout(flutterViewController.engine.binaryMessenger)

    super.awakeFromNib()
  }

  deinit {
    if let colorObserver { NotificationCenter.default.removeObserver(colorObserver) }
  }

  private func configureDesktopLayout(_ messenger: FlutterBinaryMessenger) {
    let channel = FlutterMethodChannel(name: "gcm/desktop_layout", binaryMessenger: messenger)
    layoutChannel = channel
    let defaults = UserDefaults.standard
    let key = "desktopLayout"
    channel.setMethodCallHandler { [weak self] call, result in
      switch call.method {
      case "load":
        result([
          "preferences": defaults.dictionary(forKey: key) ?? [:],
          "accent": self?.accentValue() ?? 0xFF007AFF,
        ])
      case "save":
        guard let values = call.arguments as? [String: Any] else {
          result(FlutterError(code: "invalidLayout", message: "Expected a layout dictionary", details: nil))
          return
        }
        defaults.set(values, forKey: key)
        result(nil)
      default:
        result(FlutterMethodNotImplemented)
      }
    }
    colorObserver = NotificationCenter.default.addObserver(
      forName: NSColor.systemColorsDidChangeNotification, object: nil, queue: .main
    ) { [weak self] _ in
      guard let self else { return }
      self.layoutChannel?.invokeMethod("accentChanged", arguments: self.accentValue())
    }
  }

  private func accentValue() -> Int {
    var value = 0xFF007AFF
    effectiveAppearance.performAsCurrentDrawingAppearance {
      guard let color = NSColor.controlAccentColor.usingColorSpace(.sRGB) else { return }
      let red = Int((color.redComponent * 255).rounded())
      let green = Int((color.greenComponent * 255).rounded())
      let blue = Int((color.blueComponent * 255).rounded())
      value = 0xFF000000 | (red << 16) | (green << 8) | blue
    }
    return value
  }
}
