import AppKit
import Foundation
import Testing

@testable import Murmur

@Suite("Focus, Delivery & Clipboard Protection")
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

  @Test("Native insertion verification normalizes CRLF line endings")
  func nativeInsertionExactMatch() {
    #expect(FocusSnapshot.insertionMatches("开头\r\n🧑‍💻结尾", expected: "开头\n🧑‍💻结尾"))
    #expect(!FocusSnapshot.insertionMatches("先别上线", expected: "先别上线，等确认"))
    #expect(!FocusSnapshot.insertionMatches("任何内容", expected: nil))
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

  @Test("Newer manual Cmd+C during finalizing is never overwritten")
  func newerManualCopyPreserved() {
    Self.withIsolatedEngine { engine in
      engine.transcript = "迟到的听写内容"
      engine.phase = .listening
      engine.finish()

      engine.clipboard.board.clearContents()
      engine.clipboard.board.setString("用户手动复制", forType: .string)

      engine.deliver()
      #expect(engine.clipboard.board.string(forType: .string) == "用户手动复制")
      #expect(engine.lastTranscript?.text == "迟到的听写内容")
      #expect(engine.lastTranscript?.destination == .saved)
    }
  }

  @Test("Clipboard vault snapshots and restores multiple custom pasteboard types")
  func clipboardRestoresCustomTypes() {
    Self.withIsolatedEngine { engine in
      let board = engine.clipboard.board
      let custom = NSPasteboard.PasteboardType("app.murmur.custom-payload")
      let item = NSPasteboardItem()
      item.setData(Data([0, 1, 42, 255]), forType: custom)
      item.setString("原始内容", forType: .string)
      #expect(board.writeObjects([item]))

      engine.transcript = "新口语内容"
      engine.closingCount = board.changeCount
      engine.deliver()

      #expect(board.string(forType: .string) == "新口语内容")
      #expect(engine.clipboard.restorable)

      engine.clipboard.restore()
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

  @Test("Network or hardware failure safely preserves partial transcript to clipboard")
  func sessionFailurePreservesPartialSpeech() {
    Self.withIsolatedEngine { engine in
      engine.phase = .listening
      engine.transcript = "已经说了一半的重要上下文"
      engine.handleSessionFailure("网络断开")

      #expect(engine.clipboard.board.string(forType: .string) == "已经说了一半的重要上下文")
      #expect(engine.lastTranscript?.text == "已经说了一半的重要上下文")
      #expect(engine.lastTranscript?.destination == .clipboard)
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
      #expect(engine.clipboard.board.string(forType: .string) == "原声保留")
      #expect(engine.capture == nil)
    }
  }

  @Test("Shutdown saves unfinished transcript and 24h TTL prunes it")
  func shutdownSavesAndPrunesAfter24Hours() {
    Self.withIsolatedEngine { engine in
      engine.phase = .listening
      engine.transcript = "退出前的口语"
      engine.shutdown()

      #expect(engine.lastTranscript?.text == "退出前的口语")
      #expect(engine.lastTranscript?.destination == .saved)

      engine.pruneLastTranscript(now: Date().addingTimeInterval(86_401))
      #expect(engine.lastTranscript == nil)
    }
  }

  @Test("Pure silence at deadline vanishes silently")
  func silenceVanishesCleanly() {
    Self.withIsolatedEngine { engine in
      engine.phase = .finalizing
      engine.concludeObservation()
      #expect(engine.phase == .idle)
      #expect(engine.lastError == nil)
      #expect(engine.lastTranscript == nil)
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
      #expect(engine.lastTranscript == nil)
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
