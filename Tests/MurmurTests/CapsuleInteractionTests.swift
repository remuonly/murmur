import AppKit
import XCTest

@testable import Murmur

final class CapsuleInteractionTests: XCTestCase {
  @MainActor
  func testLongDraftInteractions() async throws {
    guard ProcessInfo.processInfo.environment["MURMUR_TEST_GUI"] == "1" else {
      throw XCTSkip("设置 MURMUR_TEST_GUI=1 在桌面运行悬停和点击测试")
    }
    let app = NSApplication.shared
    app.setActivationPolicy(.accessory)
    app.finishLaunching()
    let state = Coordinator(
      defaults: UserDefaults(suiteName: UUID().uuidString)!,
      clipboard: ClipboardVault(board: .withUniqueName())
    )
    state.soundEnabled = false
    let panel = CapsulePanel(state)
    let oldPointer = CGEvent(source: nil)!.location
    defer {
      panel.orderOut(nil)
      CGWarpMouseCursorPosition(oldPointer)
      state.clipboard.board.releaseGlobally()
    }
    func wait() async {
      let until = Date().addingTimeInterval(0.45)
      while Date() < until {
        while let event = app.nextEvent(
          matching: .any, until: .distantPast, inMode: .default, dequeue: true)
        {
          app.sendEvent(event)
        }
        try? await Task.sleep(for: .milliseconds(10))
      }
    }
    func point(_ inside: Bool) -> CGPoint {
      let r = panel.frame
      return CGPoint(
        x: inside ? r.midX : r.minX - 18,
        y: NSScreen.screens[0].frame.maxY - r.midY)
    }
    func mouse(_ type: CGEventType, inside: Bool) {
      let p = point(inside)
      CGWarpMouseCursorPosition(p)
      let e = CGEvent(
        mouseEventSource: nil, mouseType: type, mouseCursorPosition: p, mouseButton: .left)!
      e.setIntegerValueField(.mouseEventClickState, value: 1)
      e.setIntegerValueField(.mouseEventWindowUnderMousePointer, value: Int64(panel.windowNumber))
      e.setIntegerValueField(
        .mouseEventWindowUnderMousePointerThatCanHandleThisEvent, value: Int64(panel.windowNumber))
      if type == .mouseMoved {
        e.postToPid(getpid())
        return
      }
      let click = NSEvent.mouseEvent(
        with: type == .leftMouseDown ? .leftMouseDown : .leftMouseUp,
        location: NSPoint(x: panel.frame.width / 2, y: panel.frame.height / 2),
        modifierFlags: [], timestamp: ProcessInfo.processInfo.systemUptime,
        windowNumber: panel.windowNumber,
        context: nil, eventNumber: 1, clickCount: 1, pressure: type == .leftMouseDown ? 1 : 0)!
      NSApp.postEvent(click, atStart: false)
    }

    state.handsFree = true
    state.phase = .listening
    state.panel = panel
    panel.present()
    await wait()
    let baseY = panel.frame.minY
    state.final = "先别上线。"
    await wait()
    let short = panel.frame.size
    state.final = (1...24).map { "第\($0)段，先别上线，等我确认。" }.joined(separator: "\n")
    state.interim = "尾句正在收敛。"
    await wait()
    let compact = panel.frame.size
    XCTAssertTrue(compact.height > short.height, "short \(short) -> compact \(compact)")
    mouse(.mouseMoved, inside: true)
    await wait()
    XCTAssertTrue(panel.frame.height >= compact.height + 80, "hover expands: \(panel.frame.size)")
    XCTAssertTrue(abs(panel.frame.minY - baseY) < 2, "bottom edge anchored")
    XCTAssertFalse(panel.isKeyWindow, "external window focus preserved")
    panel.dismiss(after: 0, duration: 0.15)
    await wait()
    XCTAssertTrue(panel.alphaValue < 0.01, "success fade")
  }
}
