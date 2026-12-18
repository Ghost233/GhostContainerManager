import Cocoa
import FlutterMacOS

class MainFlutterWindow: NSWindow {
  private var menuBarController: RunnerMenuBarController?
  private var layoutChannel: FlutterMethodChannel?
  private var observers: [NSObjectProtocol] = []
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
      NotificationCenter.default.removeObserver(observer)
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

    let center = NotificationCenter.default
    let workspaceCenter = NSWorkspace.shared.notificationCenter
    let pushUpdate: () -> Void = { [weak self] in
      guard let self else { return }
      self.layoutChannel?.invokeMethod("accentChanged", arguments: self.accentValue())
      self.layoutChannel?.invokeMethod("appearanceChanged", arguments: self.appearancePayload())
    }

    observers.append(
      center.addObserver(forName: NSColor.systemColorsDidChangeNotification, object: nil, queue: .main) { _ in
        pushUpdate()
      }
    )
    observers.append(
      workspaceCenter.addObserver(
        forName: NSWorkspace.accessibilityDisplayOptionsDidChangeNotification,
        object: nil,
        queue: .main
      ) { _ in
        pushUpdate()
      }
    )
    for name in [
      NSWindow.didBecomeKeyNotification,
      NSWindow.didResignKeyNotification,
      NSWindow.didMiniaturizeNotification,
      NSWindow.didDeminiaturizeNotification,
      NSWindow.willCloseNotification,
    ] {
      observers.append(
        center.addObserver(forName: name, object: self, queue: .main) { _ in
          pushUpdate()
        }
      )
    }
    appearanceObservation = observe(\.effectiveAppearance, options: [.new]) { _, _ in
      DispatchQueue.main.async {
        pushUpdate()
      }
    }
  }

  private func appearancePayload() -> [String: Any] {
    let isDark = effectiveAppearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua
    return [
      "accent": accentValue(),
      "appearance": isDark ? "dark" : "light",
      "highContrast": NSWorkspace.shared.accessibilityDisplayShouldIncreaseContrast,
      "reduceTransparency": NSWorkspace.shared.accessibilityDisplayShouldReduceTransparency,
      "windowKey": isKeyWindow,
      "windowVisible": isVisible && !isMiniaturized,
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
