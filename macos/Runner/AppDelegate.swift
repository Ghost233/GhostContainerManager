import Cocoa
import FlutterMacOS

@main
class AppDelegate: FlutterAppDelegate {
  private static var instanceLock: Int32 = -1
  private var reopenSource: DispatchSourceFileSystemObject?

  static func main() {
    do {
      guard let bundleIdentifier = Bundle.main.bundleIdentifier else {
        throw CocoaError(.executableLoad)
      }
      guard let lock = try ApplicationInstance.claim(bundleIdentifier: bundleIdentifier) else {
        return
      }
      instanceLock = lock
      defer { close(lock) }
      _ = NSApplicationMain(CommandLine.argc, CommandLine.unsafeArgv)
    } catch {
      NSLog("Ghost Container Manager could not start: %@", error.localizedDescription)
      exit(EXIT_FAILURE)
    }
  }

  override func applicationDidFinishLaunching(_ notification: Notification) {
    // FlutterAppDelegate forwards this notification through its registrar;
    // it does not implement the optional NSApplicationDelegate callback.
    reopenSource = ApplicationInstance.observeReopen(lock: Self.instanceLock) { [weak self] in
      (self?.mainFlutterWindow as? MainFlutterWindow)?.showMainWindow()
    }
  }

  override func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool {
    // The status item remains available when the main window is closed.
    return false
  }

  override func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
    if !flag { (mainFlutterWindow as? MainFlutterWindow)?.showMainWindow() }
    return true
  }

  override func applicationSupportsSecureRestorableState(_ app: NSApplication) -> Bool {
    return true
  }

  @IBAction func openSettings(_ sender: Any?) {
    (mainFlutterWindow as? MainFlutterWindow)?.openSettings()
  }
}
