import AppKit
import XCTest

@testable import Murmur

final class SettingsWindowTests: XCTestCase {
  @MainActor
  func testSettingsActionAndReopenReuseWindow() throws {
    guard ProcessInfo.processInfo.environment["MURMUR_TEST_GUI"] == "1" else {
      throw XCTSkip("设置 MURMUR_TEST_GUI=1 以验证原生设置窗口")
    }
    let app = NSApplication.shared
    let delegate = MurmurDelegate()
    let existing = Set(app.windows.map(ObjectIdentifier.init))
    func settingsWindows() -> [NSWindow] {
      app.windows.filter { !existing.contains(ObjectIdentifier($0)) && $0.title == "Murmur" }
    }
    defer { settingsWindows().forEach { $0.close() } }
    delegate.showPreferences()
    let first = try XCTUnwrap(settingsWindows().first)
    first.close()
    XCTAssertTrue(delegate.applicationShouldHandleReopen(app, hasVisibleWindows: false))
    delegate.showPreferences()
    XCTAssertEqual(settingsWindows(), [first])
    XCTAssertTrue(first.isVisible)
  }
}
