import AppKit
import XCTest

@testable import Murmur

final class HotkeyTests: XCTestCase {
  private func event(
    _ type: NSEvent.EventType, code: UInt16, fn: Bool, time: TimeInterval,
    modifiers: NSEvent.ModifierFlags = []
  )
    -> NSEvent
  {
    NSEvent.keyEvent(
      with: type,
      location: .zero,
      modifierFlags: fn ? modifiers.union(.function) : modifiers,
      timestamp: time,
      windowNumber: 0,
      context: nil,
      characters: "",
      charactersIgnoringModifiers: "",
      isARepeat: false,
      keyCode: code
    )!
  }

  @MainActor
  func testExactTapBoundaryAndLockedLongPress() {
    DeliveryTests.withIsolatedState { state in
      for (end, locked, expectedPhase) in [
        (1.30, false, DictationPhase.listening),
        (1.301, false, .finalizing), (2.0, true, .listening),
      ] {
        state.phase = .listening
        state.fnPhysicallyDown = true
        state.pressedAt = 1
        state.lockedDuringPress = locked
        state.handleKeyEvent(event(.flagsChanged, code: 63, fn: false, time: end))
        XCTAssertEqual(state.phase, expectedPhase)
        XCTAssertEqual(state.handsFree, expectedPhase == .listening)
        state.cancel()
      }
    }
  }

  @MainActor
  func testModifiedFnAndSettingsTestDoNotArmDictation() {
    DeliveryTests.withIsolatedState { state in
      state.settingsFnTestActive = true
      state.settingsWindowIsKey = { true }
      for flag: NSEvent.ModifierFlags in [.command, .control, .option, .shift] {
        state.handleKeyEvent(event(.flagsChanged, code: 63, fn: true, time: 1, modifiers: flag))
        state.handleKeyEvent(event(.flagsChanged, code: 63, fn: false, time: 1.1))
        XCTAssertEqual(state.fnTestGesture, "")
        XCTAssertNil(state.pressedAt)
      }
      state.handleKeyEvent(event(.flagsChanged, code: 63, fn: true, time: 1))
      XCTAssertEqual(state.fnTestGesture, "hold")
      XCTAssertNil(state.pressedAt)
      state.settingsFnTestActive = false
      state.handleKeyEvent(event(.flagsChanged, code: 63, fn: false, time: 1.2))
      XCTAssertEqual(state.phase, .idle)
      XCTAssertEqual(state.fnTestGesture, "")
    }
  }

  @MainActor
  func testLostReleaseAndFunctionCombinations() {
    DeliveryTests.withIsolatedState { state in
      for key: UInt16 in [51, 123, 122, 111] {
        state.phase = .listening
        state.pressedAt = 1
        state.fnPhysicallyDown = true
        state.handleKeyEvent(event(.keyDown, code: key, fn: true, time: 1.1))
        state.handleKeyEvent(event(.flagsChanged, code: 63, fn: false, time: 1.2))
        XCTAssertEqual(state.phase, .idle)
        XCTAssertTrue(state.drafts.isEmpty)
      }
      state.phase = .listening
      state.handsFree = true
      state.pressedAt = 2
      state.stopOnRelease = true
      state.hotkeyInterrupted()
      XCTAssertNil(state.pressedAt)
      XCTAssertFalse(state.fnPhysicallyDown)
      XCTAssertEqual(state.phase, .listening)
    }
  }

  @MainActor
  func testPreviewIsExcludedFromHandsFreeCutoff() {
    DeliveryTests.withIsolatedState { state in
      state.phase = .listening
      state.handsFree = true
      state.previewActive = true
      state.finishIfExpired(now: state.expires)
      XCTAssertEqual(state.phase, .listening)
      state.previewActive = false
      state.finishIfExpired(now: state.expires)
      XCTAssertEqual(state.phase, .finalizing)
    }
  }

  @MainActor
  func testFnArrowDuringHandsFreePreservesSession() {
    let name = UUID().uuidString
    let defaults = UserDefaults(suiteName: name)!
    let board = NSPasteboard.withUniqueName()
    defer {
      defaults.removePersistentDomain(forName: name)
      board.releaseGlobally()
    }
    let state = Coordinator(defaults: defaults, clipboard: ClipboardVault(board: board))
    state.soundEnabled = false
    state.phase = .listening
    state.handsFree = true
    state.final = "先别上线"
    state.interim = "等我确认"

    state.handleKeyEvent(event(.flagsChanged, code: HotkeyMonitor.fnKeyCode, fn: true, time: 1))
    state.handleKeyEvent(event(.keyDown, code: 123, fn: true, time: 1.05))
    state.handleKeyEvent(event(.flagsChanged, code: HotkeyMonitor.fnKeyCode, fn: false, time: 1.1))

    XCTAssertEqual(state.phase, .listening)
    XCTAssertEqual(state.final, "先别上线")
    XCTAssertEqual(state.interim, "等我确认")
    XCTAssertTrue(state.drafts.isEmpty)
    XCTAssertNil(board.string(forType: .string))

    // The next standalone Fn tap still ends the hands-free session.
    state.handleKeyEvent(event(.flagsChanged, code: HotkeyMonitor.fnKeyCode, fn: true, time: 2))
    state.handleKeyEvent(event(.flagsChanged, code: HotkeyMonitor.fnKeyCode, fn: false, time: 2.1))
    XCTAssertEqual(state.phase, .finalizing)
    state.cancel()
  }

  @MainActor
  func testEscCancelsActiveSession() {
    let name = UUID().uuidString
    let defaults = UserDefaults(suiteName: name)!
    let board = NSPasteboard.withUniqueName()
    defer {
      defaults.removePersistentDomain(forName: name)
      board.releaseGlobally()
    }
    let state = Coordinator(defaults: defaults, clipboard: ClipboardVault(board: board))
    state.soundEnabled = false
    state.phase = .listening
    state.final = "不该留下的内容"
    state.handleKeyEvent(event(.keyDown, code: HotkeyMonitor.escKeyCode, fn: false, time: 1))
    XCTAssertEqual(state.phase, .idle)
    XCTAssertEqual(state.final, "")
    XCTAssertTrue(state.drafts.isEmpty)
  }
}
