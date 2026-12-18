import Cocoa
import FlutterMacOS

class MainFlutterWindow: NSWindow {
  private var menuBarController: RunnerMenuBarController?
  private var layoutChannel: FlutterMethodChannel?
  private var observers: [(center: NotificationCenter, token: NSObjectProtocol)] = []
  private var appearanceObservation: NSKeyValueObservation?

  var isMenuBarVisible: Bool { menuBarController?.hasVisibleStatusItem == true }

  func showMainWindow() { menuBarController?.showWindow() }

  @objc func openSettings(_ sender: Any? = nil) {
    menuBarController?.openSettingsFromMenu()
  }

  override func awakeFromNib() {
    isReleasedWhenClosed = false
    styleMask.insert(.fullSizeContentView)
    titlebarAppearsTransparent = true
    titleVisibility = .hidden
    toolbarStyle = .unifiedCompact
    contentMinSize = NSSize(width: 780, height: 520)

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

    if !setFrameAutosaveName("GCMMainWindow") {
      setContentSize(NSSize(width: 1180, height: 760))
    } else if UserDefaults.standard.string(forKey: "NSWindow Frame GCMMainWindow") == nil {
      setContentSize(NSSize(width: 1180, height: 760))
      center()
    }
  }

  deinit {
    appearanceObservation?.invalidate()
    for observer in observers {
      observer.center.removeObserver(observer.token)
    }
  }

  private func configureDesktopLayout(_ messenger: FlutterBinaryMessenger) {
    let channel = FlutterMethodChannel(name: "gcm/desktop_layout", binaryMessenger: messenger)
    layoutChannel = channel
    let defaults = UserDefaults.standard
    let key = "desktopLayout"
    channel.setMethodCallHandler { [weak self] call, result in
      switch call.method {
      case "load":
        var payload = self?.appearancePayload() ?? [:]
        payload["preferences"] = defaults.dictionary(forKey: key) ?? [:]
        result(payload)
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

    addNotificationObserver(NSColor.systemColorsDidChangeNotification) { $0.pushUpdate() }
    addNotificationObserver(
      NSWorkspace.accessibilityDisplayOptionsDidChangeNotification,
      center: NSWorkspace.shared.notificationCenter
    ) { $0.pushUpdate() }
    for name in [
      NSWindow.didBecomeKeyNotification,
      NSWindow.didResignKeyNotification,
      NSWindow.didMiniaturizeNotification,
      NSWindow.didDeminiaturizeNotification,
    ] {
      addNotificationObserver(name, object: self) { $0.pushUpdate() }
    }
    // NSWindow.willCloseNotification runs synchronously while isVisible is still true.
    addNotificationObserver(NSWindow.willCloseNotification, object: self) {
      $0.pushUpdate(visible: false, key: false)
    }
    addNotificationObserver(NSApplication.didHideNotification, object: NSApp) {
      $0.pushUpdate(visible: false, key: false)
    }
    addNotificationObserver(NSApplication.didUnhideNotification, object: NSApp) {
      $0.pushUpdate()
    }
    appearanceObservation = observe(\.effectiveAppearance, options: [.new]) { [weak self] _, _ in
      DispatchQueue.main.async {
        self?.pushUpdate()
      }
    }
  }

  private func addNotificationObserver(
    _ name: Notification.Name,
    center: NotificationCenter = .default,
    object: Any? = nil,
    handler: @escaping (MainFlutterWindow) -> Void
  ) {
    let token = center.addObserver(forName: name, object: object, queue: .main) { [weak self] _ in
      guard let self else { return }
      handler(self)
    }
    observers.append((center: center, token: token))
  }

  private func pushUpdate(visible: Bool? = nil, key: Bool? = nil) {
    layoutChannel?.invokeMethod("accentChanged", arguments: accentValue())
    layoutChannel?.invokeMethod(
      "appearanceChanged",
      arguments: appearancePayload(visible: visible, key: key)
    )
  }

  private func appearancePayload(visible: Bool? = nil, key: Bool? = nil) -> [String: Any] {
    let isDark = effectiveAppearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua
    return [
      "accent": accentValue(),
      "appearance": isDark ? "dark" : "light",
      "highContrast": NSWorkspace.shared.accessibilityDisplayShouldIncreaseContrast,
      "reduceTransparency": NSWorkspace.shared.accessibilityDisplayShouldReduceTransparency,
      "windowKey": key ?? isKeyWindow,
      "windowVisible": visible ?? (isVisible && !isMiniaturized && NSApp?.isHidden != true),
    ]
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
