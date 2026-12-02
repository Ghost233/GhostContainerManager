import Cocoa
import FlutterMacOS
import XCTest
@testable import Ghost_Container_Manager

class RunnerTests: XCTestCase {
  @MainActor
  func testClosingWindowHidesDockKeepsMenuBarAndSupportsReopening() throws {
    let delegate = try XCTUnwrap(NSApp.delegate as? AppDelegate)
    let window = try XCTUnwrap(delegate.mainFlutterWindow as? MainFlutterWindow)
    window.showMainWindow()
    XCTAssertEqual(NSApp.activationPolicy(), .regular)
    window.performClose(nil)
    XCTAssertFalse(window.isVisible)
    XCTAssertEqual(NSApp.activationPolicy(), .accessory)
    XCTAssertTrue(window.isMenuBarVisible)
    XCTAssertTrue(delegate.applicationShouldHandleReopen(NSApp, hasVisibleWindows: false))
    XCTAssertTrue(window.isVisible)
    XCTAssertEqual(NSApp.activationPolicy(), .regular)
  }

  @MainActor
  func testDirectLaunchReopensExistingWindow() async throws {
    let delegate = try XCTUnwrap(NSApp.delegate as? AppDelegate)
    let window = try XCTUnwrap(delegate.mainFlutterWindow as? MainFlutterWindow)
    window.showMainWindow()
    window.performClose(nil)
    XCTAssertFalse(window.isVisible)

    let duplicate = Process()
    duplicate.executableURL = try XCTUnwrap(Bundle.main.executableURL)
    try duplicate.run()
    defer { if duplicate.isRunning { duplicate.terminate() } }

    let deadline = ContinuousClock.now.advanced(by: .seconds(8))
    while (duplicate.isRunning || !window.isVisible) && ContinuousClock.now < deadline {
      try await Task.sleep(for: .milliseconds(50))
    }
    XCTAssertFalse(duplicate.isRunning, "The second executable should exit after forwarding reopen")
    if !duplicate.isRunning { XCTAssertEqual(duplicate.terminationStatus, 0) }
    XCTAssertTrue(window.isVisible)
    XCTAssertEqual(NSApp.activationPolicy(), .regular)
  }
}
