import AppKit
import Foundation
import Testing

@testable import Murmur

@Suite("Focus, Delivery & Alchemy Split Manual Copy")
@MainActor
struct DeliveryTests {
  static func makeIsolatedConfigStore(
    config: MurmurConfig = MurmurConfig(
      provider: .gemini,
      gemini: ProviderSettings(apiKey: "test-gem-key", model: "", baseURL: ""),
      openai: ProviderSettings(apiKey: "test-openai-key", model: "", baseURL: ""),
      audio: AudioSettings(inputDevice: "default", soundEffects: false),
      launchAtLogin: false
    ),
    environment: [String: String] = [:]
  ) -> (store: ConfigStore, dir: URL) {
    let dir = FileManager.default.temporaryDirectory
      .appendingPathComponent("murmur-test-\(UUID().uuidString)", isDirectory: true)
    try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    let url = dir.appendingPathComponent("config.json")
    if let data = try? JSONEncoder().encode(config) {
      try? data.write(to: url)
    }
    let store = ConfigStore(
      fileURL: url, environment: environment, createTemplateIfMissing: false)
    return (store, dir)
  }

  static func withIsolatedEngine(
    config: MurmurConfig = MurmurConfig(
      provider: .gemini,
      gemini: ProviderSettings(apiKey: "test-gem-key", model: "", baseURL: ""),
      openai: ProviderSettings(apiKey: "test-openai-key", model: "", baseURL: ""),
      audio: AudioSettings(inputDevice: "default", soundEffects: false),
      launchAtLogin: false
    ),
    _ body: (DictationEngine) throws -> Void
  ) rethrows {
    let name = UUID().uuidString
    let defaults = UserDefaults(suiteName: name)!
    let board = NSPasteboard.withUniqueName()
    let (store, dir) = makeIsolatedConfigStore(config: config)
    defer {
      store.stopWatching()
      defaults.removePersistentDomain(forName: name)
      board.releaseGlobally()
      try? FileManager.default.removeItem(at: dir)
    }
    let engine = DictationEngine(
      configStore: store, defaults: defaults, clipboard: ClipboardVault(board: board))
    defer { engine.cancel() }
    try body(engine)
  }

  @Test("Focus requires matching field/window and strictly rejects secure fields")
  func focusMatchingAndProtectedGuards() {
    let element = AXUIElementCreateApplication(12345)
    let original = FocusSnapshot(
      field: element, app: 12345, bundleID: "com.mitchellh.ghostty",
      strategy: .blindPaste, window: element)
    var other = original
    #expect(original.matches(field: element, window: other.window))
    other.window = AXUIElementCreateApplication(12346)
    #expect(!original.matches(field: element, window: other.window))

    #expect(FocusSnapshot.isProtected(role: "AXSecureTextField", subrole: "", protectedContent: false))
    #expect(
      FocusSnapshot.isProtected(
        role: "AXTextField", subrole: "AXSecureTextField", protectedContent: false))
    #expect(FocusSnapshot.isProtected(role: "AXGroup", subrole: "", protectedContent: true))
    #expect(!FocusSnapshot.isProtected(role: "AXTextArea", subrole: "", protectedContent: false))
  }

  @Test("Native insertion verification handles CRLF, placeholder disappearance, and rejects unchanged fields")
  func nativeInsertionExactMatch() {
    #expect(FocusSnapshot.insertionMatches("开头\r\n🧑‍💻结尾", expected: "开头\n🧑‍💻结尾"))
    #expect(!FocusSnapshot.insertionMatches("先别上线", expected: "先别上线，等确认"))
    #expect(!FocusSnapshot.insertionMatches("任何内容", expected: nil))

    // Placeholder exposed as AXValue vanishes once paste succeeds
    #expect(
      FocusSnapshot.insertionMatches(
        "Hello hello 可以听到吗？\n",
        expected: "Hello hello 可以听到吗？有问题尽管问，@ 或 /\n",
        previous: "有问题尽管问，@ 或 /\n",
        inserted: "Hello hello 可以听到吗？"
      ))
    // Blocked/swallowed paste leaves field unchanged -> must fail verification
    #expect(
      !FocusSnapshot.insertionMatches(
        "旧内容",
        expected: "旧内容新增文本",
        previous: "旧内容",
        inserted: "新增文本"
      ))
  }

  @Test("Web/DOM rich editors (Orca, browsers, Electron) route to blindPaste while native AppKit stays axVerified")
  func webAndDOMEditorsRouteToBlindPaste() {
    // Electron/Chromium Tiptap/ProseMirror composer (like Orca) exposes DOM attributes
    #expect(
      FocusSnapshot.shouldUseBlindPaste(
        hasDOMAttributes: true,
        hasWebAreaAncestor: false,
        bundleID: "com.stablyai.orca"
      ))
    // Any WebView/Browser input inside AXWebArea
    #expect(
      FocusSnapshot.shouldUseBlindPaste(
        hasDOMAttributes: false,
        hasWebAreaAncestor: true,
        bundleID: "com.apple.Safari"
      ))
    // Known modern editors & terminals
    #expect(
      FocusSnapshot.shouldUseBlindPaste(
        hasDOMAttributes: false,
        hasWebAreaAncestor: false,
        bundleID: "com.todesktop.230313mzl4w4u92"
      ))
    // Genuine native macOS AppKit controls remain axVerified
    #expect(
      !FocusSnapshot.shouldUseBlindPaste(
        hasDOMAttributes: false,
        hasWebAreaAncestor: false,
        bundleID: "com.apple.Notes"
      ))
  }

  @Test("Switching away and back locks session to clipboard route")
  func switchAwayAndBackStaysClipboard() {
    Self.withIsolatedEngine { engine in
      let externalPid: pid_t = 999_991
      engine.phase = .listening
      engine.focus = FocusSnapshot(
        field: AXUIElementCreateApplication(externalPid),
        app: externalPid,
        bundleID: "com.todesktop.230313mzl4w4u92",
        strategy: .blindPaste
      )
      engine.applicationActivated(externalPid)
      #expect(engine.focus != nil)
      #expect(!engine.clipboardRoute)

      engine.applicationActivated(externalPid + 1)
      engine.applicationActivated(externalPid)
      #expect(engine.focus == nil)
      #expect(engine.clipboardRoute)
    }
  }

  @Test("No-focus delivery holds persistently in awaitingCopy without overwriting clipboard until explicit Copy click")
  func noFocusHoldsUntilExplicitCopy() {
    Self.withIsolatedEngine { engine in
      let board = engine.clipboard.board
      board.clearContents()
      board.setString("用户原有剪贴板", forType: .string)

      engine.transcript = "无焦点口语内容"
      engine.closingCount = board.changeCount
      engine.deliver()

      // Must stay parked in awaitingCopy, leaving the system clipboard and UserDefaults untouched.
      #expect(engine.phase == .awaitingCopy)
      #expect(engine.pendingCopyText == "无焦点口语内容")
      #expect(board.string(forType: .string) == "用户原有剪贴板")
      #expect(engine.defaults.data(forKey: "lastTranscript") == nil)
      #expect(engine.menuBarSymbol == "doc.on.clipboard")

      // Explicit Copy writes to clipboard now, clears transient text, and transitions to feedback.
      engine.confirmPendingCopy()
      #expect(board.string(forType: .string) == "无焦点口语内容")
      #expect(engine.phase == .feedback(.clipboard))
      #expect(engine.pendingCopyText.isEmpty)
      #expect(engine.defaults.data(forKey: "lastTranscript") == nil)
    }
  }

  @Test("Manual copy preserves pending transcript when system pasteboard write fails, allowing retry")
  func manualCopyFailurePreservesTranscriptForRetry() {
    Self.withIsolatedEngine { engine in
      let board = engine.clipboard.board
      board.clearContents()
      board.setString("原有剪贴板", forType: .string)

      engine.transcript = "重要口述文稿"
      engine.closingCount = board.changeCount
      engine.deliver()
      #expect(engine.phase == .awaitingCopy)
      #expect(engine.pendingCopyText == "重要口述文稿")

      var failNext = true
      engine.clipboard.writeDirectOverrideForTesting = { text in
        if failNext { return false }
        board.clearContents()
        return board.setString(text, forType: .string)
      }

      // First attempt fails -> must stay in awaitingCopy and keep transcript intact!
      engine.confirmPendingCopy()
      #expect(engine.phase == .awaitingCopy)
      #expect(engine.pendingCopyText == "重要口述文稿")
      #expect(engine.transcript == "重要口述文稿")
      #expect(board.string(forType: .string) == "原有剪贴板")

      // Retry succeeds -> writes to pasteboard and completes cleanly.
      failNext = false
      engine.confirmPendingCopy()
      #expect(engine.phase == .feedback(.clipboard))
      #expect(engine.pendingCopyText.isEmpty)
      #expect(board.string(forType: .string) == "重要口述文稿")
    }
  }

  @Test("ClipboardVault refuses concealed/transient password-manager items and oversized payloads")
  func clipboardSkipsSensitiveAndOversizedPayloads() {
    let board = NSPasteboard.withUniqueName()
    defer { board.releaseGlobally() }

    // 1. Password-manager concealed marker: prepareSnapshot MUST return nil without mutating board
    let concealedItem = NSPasteboardItem()
    concealedItem.setString("super-secret-password", forType: .string)
    concealedItem.setData(Data(), forType: NSPasteboard.PasteboardType("org.nspasteboard.ConcealedType"))
    board.clearContents()
    #expect(board.writeObjects([concealedItem]))
    let secretCount = board.changeCount

    let vault = ClipboardVault(board: board)
    #expect(vault.prepareSnapshot(ifUnchangedSince: secretCount) == nil)
    #expect(board.changeCount == secretCount)
    #expect(board.string(forType: .string) == "super-secret-password")

    // 2. Transient marker: also skipped cleanly
    let transientItem = NSPasteboardItem()
    transientItem.setString("ephemeral-token", forType: .string)
    transientItem.setData(Data(), forType: NSPasteboard.PasteboardType("org.nspasteboard.TransientType"))
    board.clearContents()
    #expect(board.writeObjects([transientItem]))
    #expect(vault.prepareSnapshot(ifUnchangedSince: board.changeCount) == nil)

    // 3. Oversized payload beyond snapshot byte budget returns nil cleanly
    let smallBudgetVault = ClipboardVault(board: board, maxSnapshotBytes: 64)
    board.clearContents()
    board.setString(String(repeating: "A", count: 128), forType: .string)
    #expect(smallBudgetVault.prepareSnapshot(ifUnchangedSince: board.changeCount) == nil)
  }

  @Test("Dismissing awaitingCopy discards transcript without touching clipboard or saving anything")
  func dismissAwaitingCopyLeavesZeroTrace() {
    Self.withIsolatedEngine { engine in
      let board = engine.clipboard.board
      board.clearContents()
      board.setString("原剪贴板内容", forType: .string)

      engine.transcript = "准备放弃的听写"
      engine.closingCount = board.changeCount
      engine.deliver()
      #expect(engine.phase == .awaitingCopy)

      engine.dismissPendingCopy()
      #expect(engine.phase == .idle)
      #expect(engine.pendingCopyText.isEmpty)
      #expect(engine.transcript.isEmpty)
      #expect(board.string(forType: .string) == "原剪贴板内容")
      #expect(engine.defaults.data(forKey: "lastTranscript") == nil)
    }
  }

  @Test("Newer manual Cmd+C during finalizing is never overwritten and enters awaitingCopy")
  func newerManualCopyPreserved() {
    Self.withIsolatedEngine { engine in
      engine.transcript = "迟到的听写内容"
      engine.phase = .listening
      engine.finish()

      engine.clipboard.board.clearContents()
      engine.clipboard.board.setString("用户手动复制", forType: .string)

      engine.deliver()
      #expect(engine.clipboard.board.string(forType: .string) == "用户手动复制")
      #expect(engine.phase == .awaitingCopy)
      #expect(engine.pendingCopyText == "迟到的听写内容")
      #expect(engine.defaults.data(forKey: "lastTranscript") == nil)
    }
  }

  @Test("Clipboard vault snapshots and restores multiple custom pasteboard types")
  func clipboardRestoresCustomTypes() throws {
    try Self.withIsolatedEngine { engine in
      let board = engine.clipboard.board
      let custom = NSPasteboard.PasteboardType("app.murmur.custom-payload")
      let item = NSPasteboardItem()
      item.setData(Data([0, 1, 42, 255]), forType: custom)
      item.setString("原始内容", forType: .string)
      #expect(board.writeObjects([item]))

      let gen = try #require(engine.clipboard.write("临时粘贴内容"))
      #expect(board.string(forType: .string) == "临时粘贴内容")
      #expect(engine.clipboard.restorable)

      engine.clipboard.restore(ifOwnedBy: gen)
      #expect(board.data(forType: custom) == Data([0, 1, 42, 255]))
      #expect(board.string(forType: .string) == "原始内容")
      #expect(!engine.clipboard.restorable)
    }
  }

  @Test("Delayed restore refuses to overwrite newer clipboard writes")
  func delayedRestoreRespectsNewerCopy() throws {
    try Self.withIsolatedEngine { engine in
      let clipboard = engine.clipboard
      clipboard.board.setString("旧内容", forType: .string)
      let gen = try #require(clipboard.write("第一次粘贴"))
      clipboard.board.clearContents()
      clipboard.board.setString("用户后复制的内容", forType: .string)
      clipboard.restore(ifOwnedBy: gen)
      #expect(clipboard.board.string(forType: .string) == "用户后复制的内容")
    }
  }

  @Test("Network or hardware failure holds partial transcript in awaitingCopy without overwriting clipboard")
  func sessionFailureHoldsPartialSpeechForManualCopy() {
    Self.withIsolatedEngine { engine in
      engine.clipboard.board.clearContents()
      engine.clipboard.board.setString("旧剪贴板", forType: .string)

      engine.phase = .listening
      engine.transcript = "已经说了一半的重要上下文"
      engine.handleSessionFailure("网络断开")

      #expect(engine.phase == .awaitingCopy)
      #expect(engine.pendingCopyText == "已经说了一半的重要上下文")
      #expect(engine.clipboard.board.string(forType: .string) == "旧剪贴板")
      #expect(engine.defaults.data(forKey: "lastTranscript") == nil)

      engine.confirmPendingCopy()
      #expect(engine.clipboard.board.string(forType: .string) == "已经说了一半的重要上下文")
    }
  }

  @Test("Audio route change only affects currently active capture engine")
  func audioDisconnectTargetsActiveOnly() {
    Self.withIsolatedEngine { engine in
      let active = AudioCapture()
      let stale = AudioCapture()
      engine.capture = active
      engine.phase = .listening
      engine.transcript = "原声保留"

      engine.audioConfigurationChanged(stale.engine)
      #expect(engine.phase == .listening)

      engine.audioConfigurationChanged(active.engine)
      #expect(engine.phase == .awaitingCopy)
      #expect(engine.pendingCopyText == "原声保留")
      #expect(engine.clipboard.board.string(forType: .string) == nil)
      #expect(engine.capture == nil)
    }
  }

  @Test("Shutdown never silently persists unfinished transcript and clears legacy cache")
  func shutdownNeverPersistsSilently() {
    let name = UUID().uuidString
    let defaults = UserDefaults(suiteName: name)!
    defaults.set(Data("legacy".utf8), forKey: "lastTranscript")
    let board = NSPasteboard.withUniqueName()
    let (store, dir) = Self.makeIsolatedConfigStore()
    defer {
      store.stopWatching()
      defaults.removePersistentDomain(forName: name)
      board.releaseGlobally()
      try? FileManager.default.removeItem(at: dir)
    }

    let engine = DictationEngine(
      configStore: store, defaults: defaults, clipboard: ClipboardVault(board: board))
    #expect(defaults.object(forKey: "lastTranscript") == nil)

    engine.phase = .listening
    engine.transcript = "退出前的口语"
    engine.shutdown()

    #expect(engine.phase == .idle)
    #expect(engine.pendingCopyText.isEmpty)
    #expect(defaults.object(forKey: "lastTranscript") == nil)
    #expect(board.string(forType: .string) == nil)
  }

  @Test("Pure silence at deadline vanishes silently")
  func silenceVanishesCleanly() {
    Self.withIsolatedEngine { engine in
      engine.phase = .finalizing
      engine.concludeObservation()
      #expect(engine.phase == .idle)
      #expect(engine.lastError == nil)
      #expect(engine.pendingCopyText.isEmpty)
      #expect(engine.clipboard.board.string(forType: .string) == nil)
    }
  }

  @Test("Empty speech after voice activity settles neutrally without raising an app error")
  func emptySpeechNeverRaisesError() {
    Self.withIsolatedEngine { engine in
      engine.phase = .finalizing
      engine.lastVoice = Date()
      engine.transcript = "   "
      engine.concludeObservation()

      #expect(engine.phase == .empty)
      #expect(engine.lastError == nil)
      #expect(engine.menuBarSymbol == "waveform")
      #expect(engine.pendingCopyText.isEmpty)
    }
  }

  @Test("Setup notices vs genuine runtime failures are cleanly separated and surfaced in menu bar")
  func setupNoticeVsRuntimeFailureDistinction() {
    Self.withIsolatedEngine { engine in
      #expect(NoticeSignal.missingKey(.gemini).isSetupRequired)
      #expect(NoticeSignal.missingMic.isSetupRequired)
      #expect(NoticeSignal.configError("bad json").isSetupRequired)
      #expect(!NoticeSignal.error("连接超时").isSetupRequired)

      engine.handleSessionFailure("HTTP 401")
      #expect(engine.phase == .notice(.error("HTTP 401")))
      #expect(engine.lastError == "HTTP 401")
      #expect(engine.menuBarSymbol == "waveform.badge.exclamationmark")

      // Even after the HUD fades back to idle, menu bar badge keeps surfacing the real error.
      engine.cancel()
      #expect(engine.phase == .idle)
      #expect(engine.lastError == "HTTP 401")
      #expect(engine.menuBarSymbol == "waveform.badge.exclamationmark")
    }
  }

  @Test("Synthesized tactile audio cues are click-free mono PCM WAVs")
  func synthesizedSoundCuesValid() {
    for cue in SoundCue.allCases {
      let wav = SoundEffects.synthesize(cue)
      #expect(String(decoding: wav.prefix(4), as: UTF8.self) == "RIFF")
      let payload = wav.dropFirst(44)
      #expect(payload.count.isMultiple(of: 2))
      #expect(Array(payload.prefix(2)) == [0, 0])
      #expect(Array(payload.suffix(2)) == [0, 0])
      #expect(payload.contains { $0 != 0 })
    }
  }
}
