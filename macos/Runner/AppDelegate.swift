import Cocoa
import Darwin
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

  override func applicationWillTerminate(_ notification: Notification) {
    // FlutterAppDelegate forwards this notification through its registrar;
    // it does not implement the optional NSApplicationDelegate callback.
    Self.removeEndpointFileIfOwned()
  }

  private static let maxEndpointFileBytes = 65_536

  static func removeEndpointFileIfOwned(
    at url: URL = URL.applicationSupportDirectory
      .appendingPathComponent("com.ghost233.ghostcontainermanager", isDirectory: true)
      .appendingPathComponent("mcp-endpoint.json", isDirectory: false),
    pid: pid_t = ProcessInfo.processInfo.processIdentifier
  ) {
    guard pid > 0, url.isFileURL, !url.hasDirectoryPath else { return }
    let filePath = url.path
    guard !filePath.isEmpty, !filePath.contains("\0") else { return }
    let fileName = (filePath as NSString).lastPathComponent
    let parentPath = (filePath as NSString).deletingLastPathComponent
    guard !fileName.isEmpty, fileName != ".", fileName != "..", fileName != "/",
      !parentPath.isEmpty
    else {
      return
    }

    let dirFd = parentPath.withCString { open($0, O_RDONLY | O_DIRECTORY | O_CLOEXEC) }
    guard dirFd >= 0 else { return }
    defer { close(dirFd) }

    let fd = fileName.withCString {
      openat(dirFd, $0, O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC)
    }
    guard fd >= 0 else { return }
    defer { close(fd) }

    var openedStat = stat()
    guard fstat(fd, &openedStat) == 0,
      (openedStat.st_mode & S_IFMT) == S_IFREG,
      openedStat.st_size >= 0,
      openedStat.st_size <= Int64(maxEndpointFileBytes)
    else {
      return
    }

    guard let data = readAll(from: fd, maxBytes: maxEndpointFileBytes),
      let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
      let pidNumber = json["pid"] as? NSNumber,
      CFGetTypeID(pidNumber) != CFBooleanGetTypeID(),
      !CFNumberIsFloatType(pidNumber),
      pidNumber.compare(NSNumber(value: pid)) == .orderedSame
    else {
      return
    }

    var currentStat = stat()
    let stillMatches = fileName.withCString {
      fstatat(dirFd, $0, &currentStat, AT_SYMLINK_NOFOLLOW) == 0
    }
    guard stillMatches,
      (currentStat.st_mode & S_IFMT) == S_IFREG,
      currentStat.st_dev == openedStat.st_dev,
      currentStat.st_ino == openedStat.st_ino
    else {
      return
    }

    _ = fileName.withCString { unlinkat(dirFd, $0, 0) }
  }

  private static func readAll(from fd: Int32, maxBytes: Int) -> Data? {
    var data = Data()
    var buffer = [UInt8](repeating: 0, count: 4096)
    while true {
      let count = buffer.withUnsafeMutableBytes { raw -> Int in
        guard let base = raw.baseAddress else { return -1 }
        return read(fd, base, raw.count)
      }
      if count < 0 {
        if errno == EINTR { continue }
        return nil
      }
      if count == 0 {
        return data
      }
      if data.count + count > maxBytes {
        return nil
      }
      data.append(buffer, count: count)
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
