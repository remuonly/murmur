import AppKit
import Testing

@testable import Murmur

@Suite("Hotkey & Gesture State Machine")
@MainActor
struct HotkeyTests {
  private func event(
    _ type: NSEvent.EventType,
    code: UInt16,
    fn: Bool,
    time: TimeInterval,
    modifiers: NSEvent.ModifierFlags = []
  ) -> NSEvent {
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

  @Test("Fn tap <= 300ms locks hands-free; hold > 300ms finishes on release")
  func tapVsHoldBoundary() {
    DeliveryTests.withIsolatedEngine { engine in
      engine.phase = .listening
      engine.fnPhysicallyDown = true
      engine.pressedAt = 1.0
      engine.handleKeyEvent(event(.flagsChanged, code: HotkeyMonitor.fnKeyCode, fn: false, time: 1.30))
      #expect(engine.phase == .listening)
      #expect(engine.handsFree == true)
      engine.cancel()

      engine.phase = .listening
      engine.fnPhysicallyDown = true
      engine.pressedAt = 1.0
      engine.handleKeyEvent(event(.flagsChanged, code: HotkeyMonitor.fnKeyCode, fn: false, time: 1.301))
      #expect(engine.phase == .finalizing)
      #expect(engine.handsFree == false)
      engine.cancel()
    }
  }

  @Test("Modified Fn combos do not trigger dictation")
  func modifiedFnIsIgnored() {
    DeliveryTests.withIsolatedEngine { engine in
      for flag: NSEvent.ModifierFlags in [.command, .control, .option, .shift] {
        engine.handleKeyEvent(
          event(.flagsChanged, code: HotkeyMonitor.fnKeyCode, fn: true, time: 1.0, modifiers: flag))
        engine.handleKeyEvent(
          event(.flagsChanged, code: HotkeyMonitor.fnKeyCode, fn: false, time: 1.1))
        #expect(engine.phase == .idle)
        #expect(engine.pressedAt == nil)
      }
    }
  }

  @Test("Fn + Delete / Arrow / F-keys silently cancel without leaving a trace")
  func systemCombosSilentlyCancel() {
    DeliveryTests.withIsolatedEngine { engine in
      for key: UInt16 in [51, 123, 122, 111] {
        engine.phase = .listening
        engine.pressedAt = 1.0
        engine.fnPhysicallyDown = true
        engine.handleKeyEvent(event(.keyDown, code: key, fn: true, time: 1.05))
        engine.handleKeyEvent(event(.flagsChanged, code: HotkeyMonitor.fnKeyCode, fn: false, time: 1.15))
        #expect(engine.phase == .idle)
        #expect(engine.pendingCopyText.isEmpty)
      }
    }
  }

  @Test("Fn + Arrow during hands-free preserves active dictation")
  func fnArrowDuringHandsFreePreservesSession() {
    DeliveryTests.withIsolatedEngine { engine in
      engine.phase = .listening
      engine.handsFree = true
      engine.transcript = "先别上线"

      engine.handleKeyEvent(event(.flagsChanged, code: HotkeyMonitor.fnKeyCode, fn: true, time: 1.0))
      engine.handleKeyEvent(event(.keyDown, code: 123, fn: true, time: 1.05))
      engine.handleKeyEvent(event(.flagsChanged, code: HotkeyMonitor.fnKeyCode, fn: false, time: 1.1))

      #expect(engine.phase == .listening)
      #expect(engine.transcript == "先别上线")
      #expect(engine.clipboard.board.string(forType: .string) == nil)

      engine.handleKeyEvent(event(.flagsChanged, code: HotkeyMonitor.fnKeyCode, fn: true, time: 2.0))
      engine.handleKeyEvent(event(.flagsChanged, code: HotkeyMonitor.fnKeyCode, fn: false, time: 2.1))
      #expect(engine.phase == .finalizing)
    }
  }

  @Test("Esc cancels active session and persistent awaitingCopy cleanly")
  func escCancelsActiveAndAwaitingCopyWithoutTrace() {
    DeliveryTests.withIsolatedEngine { engine in
      engine.phase = .listening
      engine.transcript = "不应留下的内容"
      engine.handleKeyEvent(event(.keyDown, code: HotkeyMonitor.escKeyCode, fn: false, time: 1.0))
      #expect(engine.phase == .idle)
      #expect(engine.transcript.isEmpty)
      #expect(engine.pendingCopyText.isEmpty)
      #expect(engine.clipboard.board.string(forType: .string) == nil)

      // Esc also dismisses persistent awaitingCopy without touching clipboard.
      engine.clipboard.board.setString("保留原剪贴板", forType: .string)
      engine.enterAwaitingCopy("待复制文本")
      #expect(engine.phase == .awaitingCopy)
      #expect(engine.phase.isCancellableWithEsc)

      engine.handleKeyEvent(event(.keyDown, code: HotkeyMonitor.escKeyCode, fn: false, time: 2.0))
      #expect(engine.phase == .idle)
      #expect(engine.pendingCopyText.isEmpty)
      #expect(engine.clipboard.board.string(forType: .string) == "保留原剪贴板")
    }
  }

  @Test("Pressing Fn during awaitingCopy discards pending text and starts a fresh session")
  func fnDuringAwaitingCopyOverridesPendingCopy() {
    let emptyKeyConfig = MurmurConfig(
      provider: .gemini,
      gemini: ProviderSettings(apiKey: "", model: "", baseURL: ""),
      openai: ProviderSettings(apiKey: "", model: "", baseURL: ""),
      audio: AudioSettings(inputDevice: "default", soundEffects: false),
      launchAtLogin: false
    )
    DeliveryTests.withIsolatedEngine(config: emptyKeyConfig) { engine in
      engine.clipboard.board.setString("原剪贴板", forType: .string)
      engine.enterAwaitingCopy("旧的待复制文本")
      #expect(engine.phase == .awaitingCopy)
      #expect(engine.pendingCopyText == "旧的待复制文本")

      engine.handleKeyEvent(event(.flagsChanged, code: HotkeyMonitor.fnKeyCode, fn: true, time: 1.0))
      #expect(engine.pendingCopyText.isEmpty)
      #expect(engine.phase == .notice(.missingKey(.gemini)))
      #expect(engine.clipboard.board.string(forType: .string) == "原剪贴板")
      engine.handleKeyEvent(event(.flagsChanged, code: HotkeyMonitor.fnKeyCode, fn: false, time: 1.1))
    }
  }

  @Test("Tap interruption and 5-minute hands-free fuse behave safely")
  func interruptionAndTimeout() {
    DeliveryTests.withIsolatedEngine { engine in
      engine.phase = .listening
      engine.handsFree = true
      engine.pressedAt = 2.0
      engine.stopOnRelease = true
      engine.hotkeyInterrupted()
      #expect(engine.pressedAt == nil)
      #expect(engine.fnPhysicallyDown == false)
      #expect(engine.phase == .listening)

      engine.finishIfExpired(now: engine.expires)
      #expect(engine.phase == .finalizing)
    }
  }

  @Test("Transient notice never blocks the next Fn press")
  func noticeNeverBlocksNextFnPress() {
    let emptyKeyConfig = MurmurConfig(
      provider: .gemini,
      gemini: ProviderSettings(apiKey: "", model: "", baseURL: ""),
      openai: ProviderSettings(apiKey: "", model: "", baseURL: ""),
      audio: AudioSettings(inputDevice: "default", soundEffects: false),
      launchAtLogin: false
    )
    DeliveryTests.withIsolatedEngine(config: emptyKeyConfig) { engine in
      engine.showNotice(.error("上次网络抖动"))
      #expect(engine.phase == .notice(.error("上次网络抖动")))

      engine.handleKeyEvent(event(.flagsChanged, code: HotkeyMonitor.fnKeyCode, fn: true, time: 1.0))
      #expect(engine.phase == .notice(.missingKey(.gemini)))
      engine.handleKeyEvent(event(.flagsChanged, code: HotkeyMonitor.fnKeyCode, fn: false, time: 1.1))
    }
  }
}
