import Cocoa
import Darwin

enum ApplicationInstance {
  // The caller keeps this descriptor open for the lifetime of the application.
  static func claim(bundleIdentifier: String) throws -> Int32? {
    let directory = URL.applicationSupportDirectory.appendingPathComponent(
      bundleIdentifier, isDirectory: true
    )
    try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    let lock = open(
      directory.appendingPathComponent("instance.lock").path,
      O_CREAT | O_RDWR | O_CLOEXEC | O_NOFOLLOW,
      S_IRUSR | S_IWUSR
    )
    guard lock >= 0 else { throw currentPOSIXError() }

    var keepLock = false
    defer { if !keepLock { close(lock) } }

    guard flock(lock, LOCK_EX | LOCK_NB) == 0 else {
      guard errno == EWOULDBLOCK else { throw currentPOSIXError() }
      // Keep a single pending request on disk so a launch-time reopen survives
      // until AppKit and the main window are ready for it.
      var pending: UInt8 = 1
      guard pwrite(lock, &pending, 1, 0) == 1 else { throw currentPOSIXError() }
      return nil
    }

    // A version that predates the lock may still be running during an update.
    if let bundleURL = runningBundleURL(bundleIdentifier: bundleIdentifier) {
      try reopen(bundleURL)
      return nil
    }
    keepLock = true
    return lock
  }

  static func observeReopen(
    lock: Int32, perform: @escaping () -> Void
  ) -> DispatchSourceFileSystemObject {
    let source = DispatchSource.makeFileSystemObjectSource(
      fileDescriptor: lock, eventMask: .write, queue: .main
    )
    func consumeRequest() {
      var pending: UInt8 = 0
      guard pread(lock, &pending, 1, 0) == 1, pending == 1 else { return }
      guard ftruncate(lock, 0) == 0 else { return }
      perform()
    }
    source.setRegistrationHandler(handler: consumeRequest)
    source.setEventHandler(handler: consumeRequest)
    source.resume()
    return source
  }

  private static func runningBundleURL(bundleIdentifier: String) -> URL? {
    let currentPID = ProcessInfo.processInfo.processIdentifier
    return NSRunningApplication.runningApplications(withBundleIdentifier: bundleIdentifier)
      .filter { app in
        app.processIdentifier != currentPID && app.isFinishedLaunching &&
          !app.isTerminated && app.bundleURL != nil
      }
      .min { ($0.launchDate ?? .distantFuture) < ($1.launchDate ?? .distantFuture) }?
      .bundleURL
  }

  private static func reopen(_ bundleURL: URL) throws {
    let process = Process()
    process.executableURL = URL(fileURLWithPath: "/usr/bin/open")
    // Open the exact running bundle through Launch Services so the existing
    // AppDelegate handles the reopen event and restores its window.
    process.arguments = ["-a", bundleURL.path]
    try process.run()
    process.waitUntilExit()
    guard process.terminationStatus == 0 else { throw POSIXError(.EIO) }
  }

  private static func currentPOSIXError() -> POSIXError {
    POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
  }
}
