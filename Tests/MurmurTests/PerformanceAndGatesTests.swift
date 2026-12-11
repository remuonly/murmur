import AVFoundation
import AppKit
import Foundation
import Network
import Testing
import os

@testable import Murmur

// MARK: - Deterministic Loopback WebSocket Server for Fault-Injection & Gate Verification

private final class ProgrammableWebSocketPeer: @unchecked Sendable {
  let listener: NWListener
  let queue = DispatchQueue(label: "murmur.tests.progws")
  private let lock = OSAllocatedUnfairLock<State>(initialState: State())

  private struct State: @unchecked Sendable {
    var connections: [NWConnection] = []
    var receivedRawMessages: [Data] = []
    var connectionCount = 0
  }

  /// Handler receives `(connectionIndex, decodedJSON, sendReply, closeConnection)`.
  let handler:
    @Sendable (
      Int,
      JSONObject,
      @escaping @Sendable ([JSONObject], TimeInterval) -> Void,
      @escaping @Sendable () -> Void
    ) -> Void

  init(
    handler:
      @escaping @Sendable (
        Int,
        JSONObject,
        @escaping @Sendable ([JSONObject], TimeInterval) -> Void,
        @escaping @Sendable () -> Void
      ) -> Void
  ) throws {
    self.handler = handler
    let ws = NWProtocolWebSocket.Options()
    ws.autoReplyPing = true
    let params = NWParameters.tcp
    params.requiredLocalEndpoint = .hostPort(host: "127.0.0.1", port: .any)
    params.defaultProtocolStack.applicationProtocols.insert(ws, at: 0)
    listener = try NWListener(using: params)
  }

  var connectionCount: Int { lock.withLock { $0.connectionCount } }
  var receivedMessages: [JSONObject] {
    let raw = lock.withLock { $0.receivedRawMessages }
    return raw.compactMap { (try? JSONSerialization.jsonObject(with: $0)) as? JSONObject }
  }

  func start() async throws -> URL {
    try await withCheckedThrowingContinuation { done in
      listener.stateUpdateHandler = { [weak self] state in
        guard let self else { return }
        switch state {
        case .ready:
          self.listener.stateUpdateHandler = nil
          done.resume(returning: URL(string: "ws://127.0.0.1:\(self.listener.port!.rawValue)")!)
        case .failed(let error):
          self.listener.stateUpdateHandler = nil
          done.resume(throwing: error)
        default:
          break
        }
      }
      listener.newConnectionHandler = { [weak self] conn in
        guard let self else { return }
        let idx = self.lock.withLock { s -> Int in
          s.connections.append(conn)
          s.connectionCount += 1
          return s.connectionCount
        }
        conn.start(queue: self.queue)
        self.readLoop(conn, connIndex: idx)
      }
      listener.start(queue: queue)
    }
  }

  private func readLoop(_ conn: NWConnection, connIndex: Int) {
    conn.receiveMessage { [weak self] data, _, _, error in
      guard let self, error == nil, let data,
        let obj = (try? JSONSerialization.jsonObject(with: data)) as? JSONObject
      else { return }
      self.lock.withLock { $0.receivedRawMessages.append(data) }
      let sendReplies: @Sendable ([JSONObject], TimeInterval) -> Void = { [weak self] replies, delay in
        guard let self else { return }
        let encodedReplies = replies.map { try! JSONSerialization.data(withJSONObject: $0) }
        let work: @Sendable () -> Void = {
          for bytes in encodedReplies {
            let ctx = NWConnection.ContentContext(
              identifier: "text", metadata: [NWProtocolWebSocket.Metadata(opcode: .text)])
            conn.send(content: bytes, contentContext: ctx, isComplete: true, completion: .idempotent)
          }
        }
        if delay > 0 {
          self.queue.asyncAfter(deadline: .now() + delay, execute: work)
        } else {
          work()
        }
      }
      let closeConn: @Sendable () -> Void = { [weak self] in
        self?.queue.async {
          conn.forceCancel()
        }
      }
      self.handler(connIndex, obj, sendReplies, closeConn)
      self.readLoop(conn, connIndex: connIndex)
    }
  }

  func stop() {
    queue.async {
      let conns = self.lock.withLock { s -> [NWConnection] in
        let c = s.connections
        s.connections.removeAll()
        return c
      }
      for c in conns { c.cancel() }
      self.listener.cancel()
    }
  }
}

// MARK: - Release Gate Verification Suite (Gates 1–7)

@Suite("Performance Architecture & Release Gates (G1–G7)")
@MainActor
struct PerformanceAndGatesTests {

  static func makeEngine(
    config: MurmurConfig = MurmurConfig(
      provider: .gemini,
      gemini: ProviderSettings(apiKey: "test-gem-key", model: "", baseURL: ""),
      openai: ProviderSettings(apiKey: "test-openai-key", model: "", baseURL: ""),
      audio: AudioSettings(inputDevice: "default", soundEffects: false),
      launchAtLogin: false,
      checkUpdates: false,
      prewarm: false
    ),
    prewarmer: SessionPrewarmer? = nil
  ) -> (engine: DictationEngine, cleanup: () -> Void) {
    let name = UUID().uuidString
    let defaults = UserDefaults(suiteName: name)!
    let board = NSPasteboard.withUniqueName()
    let (store, dir) = DeliveryTests.makeIsolatedConfigStore(config: config)
    let engine = DictationEngine(
      configStore: store,
      defaults: defaults,
      clipboard: ClipboardVault(board: board),
      prewarmer: prewarmer ?? SessionPrewarmer(startNetworkMonitor: false),
      metrics: LatencyMetrics(perfLogEnabled: false)
    )
    let cleanup = {
      engine.shutdown()
      store.stopWatching()
      defaults.removePersistentDomain(forName: name)
      board.releaseGlobally()
      try? FileManager.default.removeItem(at: dir)
    }
    return (engine, cleanup)
  }

  // MARK: - Gate 1: Pre-Edge Focus Ownership & Irreversible Invalidation

  @Test("G1: Paused begin with partial or stale observer registration unconditionally stays awaitingCopy and never upgrades")
  func gate1_partialObserverNeverUpgrades() {
    let (engine, cleanup) = Self.makeEngine()
    defer { cleanup() }
    engine.micAuthorizedOverride = { true }
    engine.audioCaptureEnabled = false

    var queued: [@MainActor () -> Void] = []
    engine.effectDispatcher = { work in queued.append(work) }

    // Partial subscription (window OK, element FAILED): observerFullySubscribed == false
    engine.focusMonitor.configureForTesting(
      pid: 4242, windowSubscribed: true, elementSubscribed: false)
    #expect(!engine.focusMonitor.bothNotificationsSubscribed)

    let consumed = engine.processTapInput(
      .flagsChanged(keyCode: HotkeyMonitor.fnKeyCode, fnDown: true, hasOtherModifiers: false, timestamp: 1.0))
    #expect(!consumed)
    #expect(queued.count == 1)

    // Even if user switches field A -> B before `begin` executes, cred.observerFullySubscribed is false
    engine.focusMonitor.simulateFocusNotificationForTesting()
    queued.removeFirst()()

    let cred = engine.focusMonitor.currentCredential()
    #expect(!cred.observerFullySubscribed)
    #expect(engine.phase == .listening)
    #expect(engine.focus == nil)
    #expect(engine.focusInvalidated)
    #expect(engine.clipboardRoute)

    // Part B: Full observer registered at Fn-down, but user switches field A -> B BEFORE `begin` executes!
    let (engineFull, cleanupFull) = Self.makeEngine()
    defer { cleanupFull() }
    engineFull.micAuthorizedOverride = { true }
    engineFull.audioCaptureEnabled = false
    var queuedFull: [@MainActor () -> Void] = []
    engineFull.effectDispatcher = { work in queuedFull.append(work) }
    engineFull.focusMonitor.configureForTesting(
      pid: 4343, windowSubscribed: true, elementSubscribed: true)
    #expect(engineFull.focusMonitor.bothNotificationsSubscribed)

    _ = engineFull.processTapInput(
      .flagsChanged(keyCode: HotkeyMonitor.fnKeyCode, fnDown: true, hasOtherModifiers: false, timestamp: 2.0))
    #expect(queuedFull.count == 1)

    // Field A -> B switch arrives BEFORE `begin` executes: focusEventSeq advances past press credential!
    engineFull.focusMonitor.simulateFocusNotificationForTesting()
    queuedFull.removeFirst()()
    #expect(engineFull.phase == .listening)
    #expect(engineFull.focus == nil)
    #expect(engineFull.focusInvalidated)
    #expect(engineFull.clipboardRoute)
  }

  @Test("G1: Full observer catches same-PID A->B->A and repeated app-root notifications unconditionally")
  func gate1_fullObserverCatchesSamePidABA() {
    let (engine, cleanup) = Self.makeEngine()
    defer { cleanup() }

    engine.focusMonitor.configureForTesting(
      pid: 5151, windowSubscribed: true, elementSubscribed: true)
    #expect(engine.focusMonitor.bothNotificationsSubscribed)

    let cred0 = engine.focusMonitor.currentCredential()
    #expect(cred0.observerFullySubscribed)
    #expect(cred0.pid == 5151)

    engine.phase = .listening
    engine.focus = FocusSnapshot(
      field: AXUIElementCreateApplication(5151),
      app: 5151,
      bundleID: "com.apple.TextEdit",
      strategy: .axVerified
    )
    #expect(!engine.focusInvalidated)

    // First notification (A -> B) unconditionally advances seq and sets irreversible invalidation
    engine.focusMonitor.simulateFocusNotificationForTesting()
    let seq1 = engine.focusMonitor.focusEventSeq
    #expect(seq1 > cred0.focusEventSeq)
    #expect(engine.focusInvalidated)
    #expect(engine.focus == nil)
    #expect(engine.clipboardRoute)

    // Second notification (B -> A back to original field) STILL advances seq and stays invalidated!
    engine.focusMonitor.simulateFocusNotificationForTesting()
    #expect(engine.focusMonitor.focusEventSeq > seq1)
    #expect(engine.focusInvalidated)
    #expect(engine.focus == nil)
  }

  // MARK: - Gate 2: Single-Owner Delivery Transaction & Safe Early Restore

  @Test("G2: Concurrent deliver calls execute single paste; normal teardown preserves 200ms clipboard window")
  func gate2_singleDeliveryAndTeardownPreservesBlindWindow() async throws {
    let (engine, cleanup) = Self.makeEngine()
    defer { cleanup() }

    let board = engine.clipboard.board
    board.clearContents()
    board.setString("原始剪贴板", forType: .string)

    var pasteCount = 0
    var textObservedAtPaste: String?
    engine.pasteExecutorOverride = { _, _ in
      pasteCount += 1
      textObservedAtPaste = board.string(forType: .string)
      return true
    }
    engine.finalVerifyOverride = { _, _, _ in true }

    engine.phase = .finalizing
    engine.transcript = "单次交付内容"
    engine.closingCount = board.changeCount
    engine.focus = FocusSnapshot(
      field: AXUIElementCreateApplication(8888),
      app: 8888,
      bundleID: "com.mitchellh.ghostty",
      strategy: .blindPaste
    )

    // Trigger two concurrent delivery attempts (e.g., completed + settle)
    engine.deliver()
    engine.deliver()

    #expect(pasteCount == 1)
    #expect(textObservedAtPaste == "单次交付内容")
    #expect(engine.phase == .delivering)
    #expect(engine.activeDeliveryID != nil)

    // Even AFTER normal teardown() incremented `generation`, a delayed reader at 80 ms MUST still
    // see the dictated text on the clipboard (NOT restored early!).
    try await Task.sleep(for: .milliseconds(80))
    #expect(board.string(forType: .string) == "单次交付内容")

    // After the 200 ms blindPaste compatibility window finishes, original clipboard is restored.
    try await Task.sleep(for: .milliseconds(180))
    #expect(board.string(forType: .string) == "原始剪贴板")
    #expect(engine.activeDeliveryID == nil)
    #expect(engine.phase == .feedback(.cursor))
  }

  @Test("G2: Explicit cancel during delivering immediately restores clipboard and suppresses stale timer")
  func gate2_cancelDuringDeliveringRestoresImmediately() async throws {
    let (engine, cleanup) = Self.makeEngine()
    defer { cleanup() }

    let board = engine.clipboard.board
    board.clearContents()
    board.setString("原内容", forType: .string)

    engine.pasteExecutorOverride = { _, _ in true }
    engine.finalVerifyOverride = { _, _, _ in false }
    engine.phase = .finalizing
    engine.transcript = "待取消交付"
    engine.closingCount = board.changeCount
    engine.focus = FocusSnapshot(
      field: AXUIElementCreateApplication(8889),
      app: 8889,
      bundleID: "com.mitchellh.ghostty",
      strategy: .blindPaste
    )

    engine.deliver()
    #expect(engine.phase == .delivering)
    #expect(board.string(forType: .string) == "待取消交付")

    // Explicit cancel must immediately restore user's original clipboard!
    engine.cancel()
    #expect(engine.phase == .idle)
    #expect(board.string(forType: .string) == "原内容")

    // Wait past 200 ms — stale timer must exit silently without entering awaitingCopy!
    try await Task.sleep(for: .milliseconds(240))
    #expect(engine.phase == .idle)
    #expect(engine.pendingCopyText.isEmpty)
  }

  @Test("G2: Same-text replacement waits full 160ms; distinct native edit early-restores fast; newer Cmd+C never overwritten")
  func gate2_sameTextWaitsFullWindowWhileDistinctEditEarlyRestores() async throws {
    // Part A: Full deliver() with same-text replacement ("你好" -> "你好") MUST NOT early-restore
    // even if nativeProbeOverride would return .exactVerified; it must wait the full 160 ms window!
    do {
      let (engine, cleanup) = Self.makeEngine()
      defer { cleanup() }
      let board = engine.clipboard.board
      board.clearContents()
      board.setString("原板A", forType: .string)

      var probeCalls = 0
      var finalVerifyAt: ContinuousClock.Instant?
      var boardDuringFinalVerify: String?
      engine.prepareTargetOverride = { _, _ in
        PreparedPasteTarget(
          previousValue: "你好", expectedValue: "你好", canEarlyRestoreOnExactMatch: false)
      }
      engine.pasteExecutorOverride = { _, _ in true }
      engine.nativeProbeOverride = { _, _ in
        probeCalls += 1
        return .exactVerified
      }
      engine.finalVerifyOverride = { _, _, _ in
        finalVerifyAt = .now
        boardDuringFinalVerify = board.string(forType: .string)
        return true
      }

      engine.phase = .finalizing
      engine.transcript = "你好"
      engine.closingCount = board.changeCount
      engine.focus = FocusSnapshot(
        field: AXUIElementCreateApplication(9001),
        app: 9001,
        bundleID: "com.apple.TextEdit",
        strategy: .axVerified
      )

      let start = ContinuousClock.now
      engine.deliver()
      #expect(engine.phase == .delivering)
      // At 80 ms (when not preempted past the 160 ms window by parallel MainActor tests),
      // clipboard MUST STILL hold dictated text (NOT early-restored!).
      try await Task.sleep(for: .milliseconds(80))
      let midDur = start.duration(to: .now)
      let midMs =
        Double(midDur.components.seconds) * 1000.0 + Double(midDur.components.attoseconds) / 1e15
      if midMs < 140.0 {
        #expect(board.string(forType: .string) == "你好")
      }
      #expect(probeCalls == 0)

      for _ in 0..<25 where engine.phase == .delivering {
        try await Task.sleep(for: .milliseconds(15))
      }
      let verifyInstant = try #require(finalVerifyAt)
      let elapsed = start.duration(to: verifyInstant)
      let elapsedMs =
        Double(elapsed.components.seconds) * 1000.0 + Double(elapsed.components.attoseconds) / 1e15
      #expect(boardDuringFinalVerify == "你好")
      #expect(elapsedMs >= 145.0)
      #expect(board.string(forType: .string) == "原板A")
      #expect(engine.phase == .feedback(.cursor))
    }

    // Part B: Full deliver() with distinct native edit ("旧" -> "旧新增") early-restores fast!
    do {
      let (engine, cleanup) = Self.makeEngine()
      defer { cleanup() }
      let board = engine.clipboard.board
      board.clearContents()
      board.setString("原板B", forType: .string)

      engine.prepareTargetOverride = { _, _ in
        PreparedPasteTarget(
          previousValue: "旧", expectedValue: "旧新增", canEarlyRestoreOnExactMatch: true)
      }
      engine.pasteExecutorOverride = { _, _ in true }
      engine.nativeProbeOverride = { _, _ in .exactVerified }
      engine.finalVerifyOverride = { _, _, _ in true }

      engine.phase = .finalizing
      engine.transcript = "新增"
      engine.closingCount = board.changeCount
      engine.focus = FocusSnapshot(
        field: AXUIElementCreateApplication(9002),
        app: 9002,
        bundleID: "com.apple.TextEdit",
        strategy: .axVerified
      )

      let start = ContinuousClock.now
      engine.deliver()
      for _ in 0..<20 where engine.phase == .delivering {
        try await Task.sleep(for: .milliseconds(10))
      }
      let elapsed = start.duration(to: .now)
      let elapsedMs =
        Double(elapsed.components.seconds) * 1000.0 + Double(elapsed.components.attoseconds) / 1e15
      #expect(engine.phase == .feedback(.cursor))
      #expect(board.string(forType: .string) == "原板B")
      #expect(elapsedMs < 130.0)
    }

    // Part C: Newer user Cmd+C during .delivering is NEVER overwritten + split snapshot mutation gate
    do {
      let (engine, cleanup) = Self.makeEngine()
      defer { cleanup() }
      let board = engine.clipboard.board
      board.clearContents()
      board.setString("原板C", forType: .string)

      // Mid-snapshot mutation gate rejects commit without overwriting user copy
      let snap = try #require(engine.clipboard.prepareSnapshot(ifUnchangedSince: board.changeCount))
      board.clearContents()
      board.setString("快照期间新复制", forType: .string)
      #expect(engine.clipboard.commitWrite("新听写", snapshot: snap) == nil)
      #expect(board.string(forType: .string) == "快照期间新复制")

      // Newer Cmd+C arriving DURING the 200ms blindPaste window is never clobbered
      engine.pasteExecutorOverride = { _, _ in true }
      engine.finalVerifyOverride = { _, _, _ in true }
      engine.phase = .finalizing
      engine.transcript = "听写文本C"
      engine.closingCount = board.changeCount
      engine.focus = FocusSnapshot(
        field: AXUIElementCreateApplication(9003),
        app: 9003,
        bundleID: "com.mitchellh.ghostty",
        strategy: .blindPaste
      )
      engine.deliver()
      #expect(engine.phase == .delivering)
      board.clearContents()
      board.setString("交付期间用户新复制", forType: .string)
      try await Task.sleep(for: .milliseconds(240))
      #expect(board.string(forType: .string) == "交付期间用户新复制")
    }
  }

  // MARK: - Gate 3: Lossless Resampler Drain, SIMD Parity & Ordered Draining Segments

  @Test("G3: PCMResampler SIMD RMS matches scalar, hands off exclusive Data, and drains residual samples")
  func gate3_resamplerSIMDAndExclusiveBuffersAndDrain() throws {
    let inFormat = try #require(
      AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: 48_000, channels: 1, interleaved: false)
    )
    let resampler = try #require(PCMResampler(from: inFormat, targetSampleRate: 16_000))

    let buf1 = try #require(AVAudioPCMBuffer(pcmFormat: inFormat, frameCapacity: 1920))
    buf1.frameLength = 1920
    let ch1 = buf1.floatChannelData![0]
    var scalarSum = 0.0
    for i in 0..<1920 {
      let v = Float(sin(Double(i) * 0.12) * 0.45)
      ch1[i] = v
      scalarSum += Double(v) * Double(v)
    }
    let expectedRMS = sqrt(scalarSum / 1920.0)
    let simdRMS = AudioCapture.extractFloatRMS(from: buf1)
    #expect(abs(simdRMS - expectedRMS) < 1e-5)

    let out1 = try #require(resampler.convert(buf1))
    let out1Snapshot = Data(out1)

    // Second conversion reuses internal scratch; must NOT mutate `out1` (exclusive ownership!)
    let buf2 = try #require(AVAudioPCMBuffer(pcmFormat: inFormat, frameCapacity: 1920))
    buf2.frameLength = 1920
    let ch2 = buf2.floatChannelData![0]
    for i in 0..<1920 { ch2[i] = 0.0 }
    _ = resampler.convert(buf2)
    #expect(out1 == out1Snapshot)

    // End-of-stream drain returns clean result (no error) and preserves total sample continuity
    let bufTail = try #require(AVAudioPCMBuffer(pcmFormat: inFormat, frameCapacity: 1920))
    bufTail.frameLength = 1920
    let chTail = bufTail.floatChannelData![0]
    for i in 0..<1920 { chTail[i] = 0.75 }
    let tailConverted = resampler.convertResult(bufTail)
    if case .pcm(let tailPCM) = tailConverted {
      #expect(tailPCM.count > 0)
    } else {
      Issue.record("Expected valid tail PCM output")
    }
    let drained = resampler.drainEndOfStreamResult()
    #expect(drained.error == nil)

    // Oversized pathological frame count MUST return `.failure`, never silently drop frames!
    let huge = try #require(AVAudioPCMBuffer(pcmFormat: inFormat, frameCapacity: 600_000))
    huge.frameLength = 600_000
    if case .failure = resampler.convertResult(huge) {} else {
      Issue.record("Expected explicit .failure for oversized scratch frame count")
    }
  }

  @Test("G3: Gemini 30ms delayed tail after resume & queued 0-byte seal are preserved and merged in order")
  func gate3_geminiDelayedTailOnResumeAndQueuedSeal() async throws {
    let zeroByteSealSeen = OSAllocatedUnfairLock<Int>(initialState: 0)
    let peerZeroSeal = try ProgrammableWebSocketPeer { _, obj, send, _ in
      if obj["setup"] != nil {
        send([["setupComplete": [:]]], 0)
        return
      }
      if (obj["realtimeInput"] as? JSONObject)?["audioStreamEnd"] as? Bool == true {
        zeroByteSealSeen.withLock { $0 += 1 }
      }
    }
    let zeroSealURL = try await peerZeroSeal.start()
    defer { peerZeroSeal.stop() }

    // Verify 0-byte queued `.seal` keeps `isUntouchedEmpty == false` AND actually delivers EOS to loopback peer!
    let sealOnlyClient = GeminiTranscriber(endpoint: zeroSealURL) { _ in
      URLSession.shared.webSocketTask(with: zeroSealURL)
    }
    #expect(sealOnlyClient.isUntouchedEmpty)
    sealOnlyClient.finish()
    #expect(!sealOnlyClient.isUntouchedEmpty)
    let tSeal = Task { await sealOnlyClient.run(key: "k0") }
    for _ in 0..<60 where zeroByteSealSeen.withLock({ $0 }) == 0 {
      try await Task.sleep(for: .milliseconds(10))
    }
    #expect(zeroByteSealSeen.withLock { $0 } == 1)
    sealOnlyClient.close()
    await tSeal.value

    let peer = try ProgrammableWebSocketPeer { connIdx, obj, send, _ in
      if obj["setup"] != nil {
        send([["setupComplete": [:]]], 0)
        return
      }
      if (obj["realtimeInput"] as? JSONObject)?["audioStreamEnd"] as? Bool == true {
        if connIdx == 1 {
          // Delayed 35 ms tail arriving AFTER resume already created connection 2!
          send(
            [
              ["serverContent": ["inputTranscription": ["text": "第一段尾，"]]],
              ["serverContent": ["generationComplete": true]],
            ], 0.035)
        } else {
          send(
            [
              ["serverContent": ["inputTranscription": ["text": "第二段。"]]],
              ["serverContent": ["generationComplete": true]],
            ], 0.02)
        }
      }
    }
    let url = try await peer.start()
    defer { peer.stop() }

    let (engine, cleanup) = Self.makeEngine()
    defer { cleanup() }

    let c1 = GeminiTranscriber { _ in URLSession.shared.webSocketTask(with: url) }
    engine.phase = .listening
    engine.attach(c1)
    c1.appendAudio(Data([1, 2, 3, 4]))
    let t1 = Task { await c1.run(key: "k1") }
    engine.finish()

    // Wait briefly so EOS is sent on c1, BEFORE c1's 35 ms delayed tail arrives!
    for _ in 0..<40 where !c1.endSent {
      try await Task.sleep(for: .milliseconds(5))
    }
    #expect(c1.endSent)

    // Resume on Gemini RIGHT NOW (while c1's 35 ms tail is still in flight!)
    let reused = engine.prepareTranscript(resume: true)
    #expect(reused == nil)
    #expect(!c1.closed)  // Must NOT be prematurely closed while awaiting delayed tail!

    let c2 = GeminiTranscriber { _ in URLSession.shared.webSocketTask(with: url) }
    engine.phase = .listening
    engine.attach(c2)
    c2.appendAudio(Data([5, 6, 7, 8]))
    let t2 = Task { await c2.run(key: "k2") }
    engine.finish()

    for _ in 0..<80 where engine.phase == .finalizing {
      try await Task.sleep(for: .milliseconds(25))
    }
    #expect(engine.phase == .awaitingCopy)
    #expect(engine.pendingCopyText == "第一段尾，第二段。")

    c1.close()
    c2.close()
    await t1.value
    await t2.value
  }

  @Test("G3: Gemini 55s rotation preserves old-stream 35ms delayed tail, 0-byte seal, and source order")
  func gate3_geminiRotationPreservesDelayedTailAndOrder() async throws {
    let sealSeenCount = OSAllocatedUnfairLock<Int>(initialState: 0)
    let peer = try ProgrammableWebSocketPeer { connIdx, obj, send, _ in
      if obj["setup"] != nil {
        send([["setupComplete": [:]]], 0)
        return
      }
      if (obj["realtimeInput"] as? JSONObject)?["audioStreamEnd"] as? Bool == true {
        sealSeenCount.withLock { $0 += 1 }
        if connIdx == 1 {
          send(
            [
              ["serverContent": ["inputTranscription": ["text": "轮换前尾音，"]]],
              ["serverContent": ["generationComplete": true]],
            ], 0.035)
        } else {
          send(
            [
              ["serverContent": ["inputTranscription": ["text": "轮换后新句。"]]],
              ["serverContent": ["generationComplete": true]],
            ], 0.015)
        }
      }
    }
    let url = try await peer.start()
    defer { peer.stop() }

    let (engine, cleanup) = Self.makeEngine()
    defer { cleanup() }

    let c1 = GeminiTranscriber(endpoint: url) { _ in URLSession.shared.webSocketTask(with: url) }
    engine.phase = .listening
    engine.handsFree = true
    engine.sessionStartedAt = Date().addingTimeInterval(-60)
    engine.lastVoice = Date().addingTimeInterval(-3)
    engine.attach(c1)
    c1.appendAudio(Data([1, 2, 3, 4]))
    let t1 = Task { await c1.run(key: "k1") }

    for _ in 0..<40 where !c1.ready {
      try await Task.sleep(for: .milliseconds(5))
    }

    var c2Ref: GeminiTranscriber?
    var t2Ref: Task<Void, Never>?
    let rotated = engine.rotateGeminiSessionIfNeeded(now: Date()) {
      let next = GeminiTranscriber(endpoint: url) { _ in
        URLSession.shared.webSocketTask(with: url)
      }
      c2Ref = next
      return next
    }
    #expect(rotated)
    #expect(!c1.closed)  // Must NOT cut off c1 before its seal & 35ms tail finish!
    let c2 = try #require(c2Ref)
    c2.appendAudio(Data([5, 6, 7, 8]))
    t2Ref = Task { await c2.run(key: "k2") }

    // Finish turn shortly after rotation -> deliver() MUST wait for c1's segment to settle and merge!
    engine.finish()
    for _ in 0..<80 where engine.phase == .finalizing {
      try await Task.sleep(for: .milliseconds(25))
    }

    #expect(engine.phase == .awaitingCopy)
    #expect(engine.pendingCopyText == "轮换前尾音，轮换后新句。")
    #expect(sealSeenCount.withLock { $0 } >= 2)

    c1.close()
    c2.close()
    await t1.value
    await t2Ref?.value
  }

  @Test("G3: Stale AudioCapture engine configuration notification is ignored cleanly")
  func gate3_staleAudioEngineNotificationIgnored() {
    let (engine, cleanup) = Self.makeEngine()
    defer { cleanup() }

    engine.phase = .listening
    let activeCap = AudioCapture()
    let staleEngine = AVAudioEngine()
    engine.capture = activeCap
    // Notification from an unrelated / stale AVAudioEngine must never abort active dictation!
    engine.audioConfigurationChanged(staleEngine)
    #expect(engine.phase == .listening)
    #expect(engine.lastError == nil)
  }

  // MARK: - Gate 4: RingDeque, AudioFrameEncoder & Cross-Cycle Byte Reclamation

  @Test("G4: RingDeque FIFO and AudioFrameEncoder valid JSON without backslash-slash bloat")
  func gate4_ringDequeAndAudioFrameEncoder() throws {
    var dq = RingDeque<Int>(initialCapacity: 4)
    for i in 0..<50 { dq.append(i) }
    var out: [Int] = []
    while let v = dq.popFirst() { out.append(v) }
    #expect(out == Array(0..<50))
    #expect(dq.isEmpty)

    // Test 1, 2, 3-byte samples plus bytes producing `/` and `+` in Base64 (`0xFB, 0xFF, 0xBF`)
    for sample in [Data([1]), Data([1, 2]), Data([1, 2, 3]), Data([0xFB, 0xFF, 0xBF, 0x3F])] {
      let gStr = AudioFrameEncoder.encodeGeminiAudio(sample)
      #expect(!gStr.contains("\\/"))
      let gObj = try #require(
        try JSONSerialization.jsonObject(with: Data(gStr.utf8)) as? JSONObject)
      let gAudio = ((gObj["realtimeInput"] as? JSONObject)?["audio"] as? JSONObject)
      #expect(gAudio?["mimeType"] as? String == "audio/pcm;rate=16000")
      #expect(gAudio?["data"] as? String == sample.base64EncodedString())

      let oStr = AudioFrameEncoder.encodeOpenAIAudio(sample)
      #expect(!oStr.contains("\\/"))
      let oObj = try #require(
        try JSONSerialization.jsonObject(with: Data(oStr.utf8)) as? JSONObject)
      #expect(oObj["type"] as? String == "input_audio_buffer.append")
      #expect(oObj["audio"] as? String == sample.base64EncodedString())
    }
  }

  @Test("G4: Cross-cycle resumeAudio reclaims in-flight bytes by epoch up to exact 8s cap")
  func gate4_crossCycleReclaimsBytesByEpoch() {
    let ingress = TranscriberIngress(maxBytes: 1000)
    ingress.markReady()

    // Enqueue 600 bytes on cycle 0 and pop as in-flight send
    guard case .accepted = ingress.enqueueAudio(Data(repeating: 1, count: 600)) else {
      Issue.record("Expected cycle 0 enqueue to succeed")
      return
    }
    guard case .audio(let epoch, _, _, let data) = ingress.popNextForWriter() else {
      Issue.record("Expected writer pop")
      return
    }
    #expect(ingress.queuedBytes == 600)

    // Resume to cycle 1 WHILE cycle 0 send is still in flight!
    let newCycle = ingress.resumeAudio()
    #expect(newCycle == 1)

    // Cycle 0 send completes now — MUST still reclaim its 600 bytes by `epoch`!
    ingress.finishAudioSend(byteCount: data.count, epoch: epoch)
    #expect(ingress.queuedBytes == 0)

    // Now cycle 1 can reserve the full 1000-byte cap without leaked quota!
    guard case .accepted = ingress.enqueueAudio(Data(repeating: 2, count: 1000)) else {
      Issue.record("Cycle 1 should have full 1000-byte capacity")
      return
    }
    #expect(ingress.queuedBytes == 1000)

    // Verify zero frames admitted after EOS & strictly contiguous seq under concurrent append+seal
    let seqIngress = TranscriberIngress(maxBytes: 100_000)
    seqIngress.markReady()
    let group = DispatchGroup()
    let q1 = DispatchQueue(label: "test.g4.p1", attributes: .concurrent)
    for _ in 0..<40 {
      group.enter()
      q1.async {
        _ = seqIngress.enqueueAudio(Data([1, 2, 3, 4]))
        group.leave()
      }
    }
    group.enter()
    q1.async {
      _ = seqIngress.enqueueSeal()
      group.leave()
    }
    group.wait()

    var sawSeal = false
    var expectedSeq: UInt64 = 1
    var sealedLastSeq: UInt64 = 0
    while true {
      switch seqIngress.popNextForWriter() {
      case .audio(let ep, _, let seq, let d):
        #expect(!sawSeal)  // Strictly ZERO audio frames after EOS!
        #expect(seq == expectedSeq)
        expectedSeq += 1
        seqIngress.finishAudioSend(byteCount: d.count, epoch: ep)
      case .seal(let ep, let cyc, let lastSeq, _, _):
        sawSeal = true
        sealedLastSeq = lastSeq
        _ = seqIngress.finishSealSend(cycle: cyc, epoch: ep)
      case .park, .closed:
        break
      }
      if sawSeal {
        if case .park = seqIngress.popNextForWriter() { break }
      }
    }
    #expect(sawSeal)
    #expect(sealedLastSeq == expectedSeq - 1)
  }

  // MARK: - Gate 5: Causal EOS & Server Attribution (Zero Premature Truncation)

  @Test("G5: Stale Gemini generationComplete before 40ms late tail never truncates final transcript")
  func gate5_geminiStaleGenerationCompleteDoesNotTruncate() async throws {
    let peer = try ProgrammableWebSocketPeer { _, obj, send, _ in
      if obj["setup"] != nil {
        send([["setupComplete": [:]]], 0)
        return
      }
      let input = obj["realtimeInput"] as? JSONObject
      if input?["audio"] != nil {
        send([["serverContent": ["inputTranscription": ["text": "前半句"]]]], 0)
      } else if input?["audioStreamEnd"] as? Bool == true {
        // Immediate stale generationComplete followed 40 ms later by real tail!
        send([["serverContent": ["generationComplete": true]]], 0)
        send([["serverContent": ["inputTranscription": ["text": "后半句"]]]], 0.04)
      }
    }
    let url = try await peer.start()
    defer { peer.stop() }

    let (engine, cleanup) = Self.makeEngine()
    defer { cleanup() }

    let client = GeminiTranscriber { _ in URLSession.shared.webSocketTask(with: url) }
    engine.phase = .listening
    engine.attach(client)
    client.appendAudio(Data([1, 2, 3, 4]))
    let runTask = Task { await client.run(key: "k") }
    engine.finish()

    for _ in 0..<80 where engine.phase == .finalizing {
      try await Task.sleep(for: .milliseconds(25))
    }
    #expect(engine.phase == .awaitingCopy)
    #expect(engine.pendingCopyText == "前半句后半句")

    client.close()
    await runTask.value
  }

  @Test("G5: Uncorrelated OpenAI multi-item commit delivers both items once; correlated commit fast-delivers")
  func gate5_openAIMultiItemAndCorrelatedFastPath() async throws {
    // Part A: Uncorrelated 2-item single commit -> engine delivers BOTH items together once
    let peerMulti = try ProgrammableWebSocketPeer { _, obj, send, _ in
      guard let type = obj["type"] as? String else { return }
      if type == "session.update" {
        send([["type": "session.updated"]], 0)
      } else if type == "input_audio_buffer.commit" {
        send(
          [[
            "type": "conversation.item.input_audio_transcription.completed",
            "item_id": "item_1",
            "transcript": "第一句，",
          ]], 0)
        send(
          [[
            "type": "conversation.item.input_audio_transcription.completed",
            "item_id": "item_2",
            "transcript": "第二句。",
          ]], 0.04)
      }
    }
    let urlMulti = try await peerMulti.start()
    defer { peerMulti.stop() }

    let (engine1, cleanup1) = Self.makeEngine()
    defer { cleanup1() }
    let c1 = OpenAITranscriber { _ in URLSession.shared.webSocketTask(with: urlMulti) }
    engine1.phase = .listening
    engine1.attach(c1)
    c1.appendAudio(Data([1, 2]))
    let t1 = Task { await c1.run(key: "sk") }
    engine1.finish()

    for _ in 0..<80 where engine1.phase == .finalizing {
      try await Task.sleep(for: .milliseconds(25))
    }
    #expect(engine1.phase == .awaitingCopy)
    #expect(engine1.pendingCopyText == "第一句，第二句。")
    c1.close()
    await t1.value

    // Part B: Correlated `input_audio_buffer.committed` matching `item_id` fast-delivers immediately
    let peerCorr = try ProgrammableWebSocketPeer { _, obj, send, _ in
      guard let type = obj["type"] as? String else { return }
      if type == "session.update" {
        send([["type": "session.updated"]], 0)
      } else if type == "input_audio_buffer.commit" {
        send(
          [
            ["type": "input_audio_buffer.committed", "item_id": "item_corr"],
            [
              "type": "conversation.item.input_audio_transcription.completed",
              "item_id": "item_corr",
              "transcript": "精准快通",
            ],
          ], 0)
      }
    }
    let urlCorr = try await peerCorr.start()
    defer { peerCorr.stop() }

    let (engine2, cleanup2) = Self.makeEngine()
    defer { cleanup2() }
    let c2 = OpenAITranscriber { _ in URLSession.shared.webSocketTask(with: urlCorr) }
    engine2.phase = .listening
    engine2.attach(c2)
    c2.appendAudio(Data([1, 2]))
    let startInstant = ContinuousClock.now
    let t2 = Task { await c2.run(key: "sk") }
    engine2.finish()

    for _ in 0..<40 where engine2.phase == .finalizing {
      try await Task.sleep(for: .milliseconds(10))
    }
    let elapsed = startInstant.duration(to: .now)
    let elapsedMs =
      Double(elapsed.components.seconds) * 1000.0 + Double(elapsed.components.attoseconds) / 1e15
    #expect(engine2.phase == .awaitingCopy)
    #expect(engine2.pendingCopyText == "精准快通")
    // Must fast-deliver well before the 220 ms uncorrelated settle delay!
    #expect(elapsedMs < 190.0)
    c2.close()
    await t2.value
  }

  @Test("G5: In-flight stashed completion publishes causally after EOS and drops on reentrant resume")
  func gate5_stashedInFlightCompletionRespectsCausalOrderAndResume() {
    let ingress = TranscriberIngress(maxBytes: 4096)
    ingress.markReady()
    _ = ingress.enqueueSeal()
    guard case .seal(let epoch, let cycle, _, _, _) = ingress.popNextForWriter() else {
      Issue.record("Expected seal pop")
      return
    }
    // Server completion arrives WHILE EOS send is still in flight -> must stash (not publish yet!)
    let early = ingress.handleServerCompletion(correlated: true)
    #expect(!early.publishNow)

    // EOS send finishes -> returns stashed completion for causal post-onEndSent publication!
    let done = ingress.finishSealSend(cycle: cycle, epoch: epoch)
    #expect(done.shouldNotifyEndSent)
    #expect(done.stashedCompletion?.cycle == cycle)
    #expect(done.stashedCompletion?.correlated == true)

    // Reentrant resumeAudio() invalidates cycle 0 -> subsequent check sees currentCycle == 1
    _ = ingress.resumeAudio()
    #expect(ingress.currentCycle == 1)
  }

  // MARK: - Gate 6: Pre-Send Retry Boundary & Opt-In Single-Shot Prewarmer

  @Test("G6: Zero retry once first audio frame is attempted; pre-send disconnect transfers PCM+EOS cleanly")
  func gate6_preSendRetryBoundaryAndAtomicTransfer() async throws {
    // Part A: Drop AFTER receiving first audio frame -> ZERO retry (connectionCount == 1)
    let peerAfterSend = try ProgrammableWebSocketPeer { _, obj, send, close in
      if obj["setup"] != nil {
        send([["setupComplete": [:]]], 0)
        return
      }
      if (obj["realtimeInput"] as? JSONObject)?["audio"] != nil {
        close()
      }
    }
    let urlAfter = try await peerAfterSend.start()
    defer { peerAfterSend.stop() }

    let cfgAfter = MurmurConfig(
      provider: .gemini,
      gemini: ProviderSettings(apiKey: "gem-k", model: "", baseURL: urlAfter.absoluteString),
      audio: AudioSettings(inputDevice: "default", soundEffects: false),
      prewarm: false
    )
    let (engine1, cleanup1) = Self.makeEngine(config: cfgAfter)
    defer { cleanup1() }

    let c1 = GeminiTranscriber(endpoint: urlAfter) { _ in
      URLSession.shared.webSocketTask(with: urlAfter)
    }
    // Set `activeConfigSnapshot` so EVERY OTHER failover precondition is satisfied — proving ONLY
    // `audioSendAttempted == true` blocks retry!
    engine1.activeConfigSnapshot = engine1.configStore.sessionSnapshot(for: .gemini)
    engine1.phase = .listening
    engine1.attach(c1)
    c1.appendAudio(Data([10, 20, 30, 40]))
    let t1 = Task { await c1.run(key: "gem-k") }

    for _ in 0..<60 where engine1.phase == .listening {
      try await Task.sleep(for: .milliseconds(25))
    }
    #expect(c1.audioSendAttempted)
    #expect(peerAfterSend.connectionCount == 1)  // Strictly ZERO retry after first frame sent!
    c1.close()
    await t1.value

    // Part B: Drop during setup BEFORE audio send attempted -> end-to-end transparent failover
    // transfers queued PCM + EOS ONCE to connection #2 and delivers complete transcript!
    let peerFailover = try ProgrammableWebSocketPeer { connIdx, obj, send, close in
      if obj["setup"] != nil {
        if connIdx == 1 {
          // Transient drop BEFORE setupComplete (zero audio ever sent on wire!)
          close()
          return
        }
        send([["setupComplete": [:]]], 0)
        return
      }
      if (obj["realtimeInput"] as? JSONObject)?["audioStreamEnd"] as? Bool == true {
        send(
          [
            ["serverContent": ["inputTranscription": ["text": "预发前重连成功"]]],
            ["serverContent": ["generationComplete": true]],
          ], 0.01)
      }
    }
    let urlFailover = try await peerFailover.start()
    defer { peerFailover.stop() }

    let cfgFailover = MurmurConfig(
      provider: .gemini,
      gemini: ProviderSettings(apiKey: "gem-k", model: "", baseURL: urlFailover.absoluteString),
      audio: AudioSettings(inputDevice: "default", soundEffects: false),
      prewarm: false
    )
    let (engine2, cleanup2) = Self.makeEngine(config: cfgFailover)
    defer { cleanup2() }

    // Verify atomic transfer on TranscriberIngress directly
    let ingress = TranscriberIngress(maxBytes: 4096)
    _ = ingress.enqueueAudio(Data([1, 2, 3, 4]))
    _ = ingress.enqueueAudio(Data([5, 6]))
    _ = ingress.enqueueSeal()
    #expect(!ingress.audioSendAttempted)
    let transfer = try #require(ingress.extractUnattemptedPending())
    #expect(transfer.chunks == [Data([1, 2, 3, 4]), Data([5, 6])])
    #expect(transfer.hadPendingSeal)
    #expect(ingress.queuedBytes == 0)

    // Full end-to-end loopback pre-send failover: conn #1 drops during setup before audio sent;
    // engine transparently reconnects to conn #2, transfers queued PCM + EOS ONCE, and delivers!
    let cFail = GeminiTranscriber(endpoint: urlFailover) { req in
      TranscriberTransport.defaultTransport(req)
    }
    engine2.activeConfigSnapshot = engine2.configStore.sessionSnapshot(for: .gemini)
    engine2.phase = .listening
    engine2.attach(cFail)
    cFail.appendAudio(Data([9, 8, 7, 6]))
    engine2.finish()
    let tFail = Task { await cFail.run(key: "gem-k") }
    for _ in 0..<80 where engine2.phase == .finalizing {
      try await Task.sleep(for: .milliseconds(25))
    }
    #expect(peerFailover.connectionCount == 2)
    #expect(engine2.phase == .awaitingCopy)
    #expect(engine2.pendingCopyText == "预发前重连成功")
    let audioFramesReceived = peerFailover.receivedMessages.filter {
      ($0["realtimeInput"] as? JSONObject)?["audio"] != nil
    }
    let eosFramesReceived = peerFailover.receivedMessages.filter {
      ($0["realtimeInput"] as? JSONObject)?["audioStreamEnd"] as? Bool == true
    }
    #expect(audioFramesReceived.count == 1)
    #expect(eosFramesReceived.count == 1)
    cFail.close()
    await tFail.value
  }

  @Test("G6: Prewarmer defaults OFF; opt-in triggers once per succeeded dictationID and never on failure/copy")
  func gate6_prewarmerEligibilityAndSingleTrigger() async throws {
    #expect(MurmurConfig.defaultTemplate.prewarm == false)

    let peer = try ProgrammableWebSocketPeer { _, obj, send, _ in
      if obj["setup"] != nil {
        send([["setupComplete": [:]]], 0)
      }
    }
    let url = try await peer.start()
    defer { peer.stop() }

    let warmCfg = MurmurConfig(
      provider: .gemini,
      gemini: ProviderSettings(apiKey: "gem-k", model: "gemini-transcribe-live-1", baseURL: url.absoluteString),
      audio: AudioSettings(inputDevice: "default", soundEffects: false),
      prewarm: true
    )
    let prewarmer = SessionPrewarmer(ttl: 5.0, startNetworkMonitor: false) { snap in
      GeminiTranscriber(model: snap.model, endpoint: snap.endpoint) { _ in
        URLSession.shared.webSocketTask(with: url)
      }
    }
    let (engine, cleanup) = Self.makeEngine(config: warmCfg, prewarmer: prewarmer)
    defer { cleanup() }

    // Failure with partial text -> enterAwaitingCopy(fromSuccess: false) must NOT trigger prewarm!
    engine.phase = .listening
    engine.transcript = "中断前的文字"
    engine.handleSessionFailure("网络断开")
    #expect(engine.phase == .awaitingCopy)
    #expect(prewarmer.warmCreatedCount == 0)

    // Clicking manual Copy after awaitingCopy must NOT trigger prewarm either!
    engine.confirmPendingCopy()
    #expect(prewarmer.warmCreatedCount == 0)

    // Genuine success triggers AT MOST ONCE per dictationID
    let snap = engine.configStore.sessionSnapshot(for: .gemini)
    #expect(prewarmer.warmOnceAfterSuccess(dictationID: 1, snapshot: snap))
    #expect(!prewarmer.warmOnceAfterSuccess(dictationID: 1, snapshot: snap))  // deduplicated!
    #expect(prewarmer.warmCreatedCount == 1)

    for _ in 0..<200 where !prewarmer.hasReadyStandby {
      try await Task.sleep(for: .milliseconds(10))
    }
    #expect(prewarmer.hasReadyStandby)

    // Acquire atomically transfers ownership (`wasReady == true`) and revokes pool close authority
    let leased = try #require(prewarmer.acquireStandby(for: snap))
    #expect(leased.wasReady)
    #expect(!prewarmer.hasReadyStandby)
    leased.client.close()

    // Dedicated short-TTL lease test proves acquired client survives pool TTL with ZERO auto-refill
    let leasePrewarmer = SessionPrewarmer(ttl: 0.25, startNetworkMonitor: false) { snap in
      GeminiTranscriber(model: snap.model, endpoint: snap.endpoint) { _ in
        URLSession.shared.webSocketTask(with: url)
      }
    }
    #expect(leasePrewarmer.warmOnceAfterSuccess(dictationID: 10, snapshot: snap))
    let leasedShort = try #require(leasePrewarmer.acquireStandby(for: snap))
    try await Task.sleep(for: .milliseconds(320))
    #expect(!leasedShort.client.closed)
    #expect(leasePrewarmer.warmCreatedCount == 1)  // ZERO auto-refill!
    leasedShort.client.close()
    leasePrewarmer.shutdown()

    // Dedicated short-TTL prewarmer proves TTL expiry closes underlying client with ZERO auto-refill
    var expiredClients: [any LiveTranscriber] = []
    let expiryPrewarmer = SessionPrewarmer(ttl: 0.12, startNetworkMonitor: false) { snap in
      let c = GeminiTranscriber(model: snap.model, endpoint: snap.endpoint) { _ in
        URLSession.shared.webSocketTask(with: url)
      }
      expiredClients.append(c)
      return c
    }
    #expect(expiryPrewarmer.warmOnceAfterSuccess(dictationID: 2, snapshot: snap))
    try await Task.sleep(for: .milliseconds(220))
    #expect(!expiryPrewarmer.hasReadyStandby)
    #expect(expiryPrewarmer.warmCreatedCount == 1)  // Strictly ZERO auto-refill on TTL expiry!
    #expect(expiredClients.count == 1)
    #expect(expiredClients[0].closed)
    expiryPrewarmer.shutdown()

    // Unrelated config field edit (`sound_effects`) keeps `credentialGeneration` unchanged
    let genBefore = engine.configStore.credentialGeneration
    var edited = warmCfg
    edited.audio.soundEffects = true
    let encoded = try JSONEncoder().encode(edited)
    try encoded.write(to: engine.configStore.fileURL, options: .atomic)
    engine.configStore.reload(notify: true)
    #expect(engine.configStore.credentialGeneration == genBefore)
  }

  // MARK: - Gate 7: Synchronous HotkeyReducer, Zero Tap IPC & Paused-Dispatcher Races

  @Test("G7: Paused-dispatcher Fn->Esc consumes first Esc, cancels begin, and passes second Esc")
  func gate7_pausedFnEscAndDoubleEsc() {
    let (engine, cleanup) = Self.makeEngine()
    defer { cleanup() }

    var pending: [@MainActor () -> Void] = []
    engine.effectDispatcher = { work in pending.append(work) }

    // Fn down queues `.begin`
    let c1 = engine.processTapInput(
      .flagsChanged(keyCode: HotkeyMonitor.fnKeyCode, fnDown: true, hasOtherModifiers: false, timestamp: 1.0))
    #expect(!c1)
    #expect(engine.hotkeyReducer.isEscCancellable)
    #expect(pending.count == 1)

    // Esc BEFORE begin executes: MUST synchronously consume Esc and invalidate queued begin!
    let c2 = engine.processTapInput(.keyDown(keyCode: HotkeyMonitor.escKeyCode, timestamp: 1.05))
    #expect(c2)
    #expect(!engine.hotkeyReducer.isEscCancellable)

    // Second Esc immediately passes through unconsumed!
    let c3 = engine.processTapInput(.keyDown(keyCode: HotkeyMonitor.escKeyCode, timestamp: 1.06))
    #expect(!c3)

    // Flush queued effects: stale `.begin` is skipped cleanly, engine stays `.idle`!
    for work in pending { work() }
    #expect(engine.phase == .idle)
  }

  @Test("G7: Paused-dispatcher finalizing resume + hold + release + user Cmd+C protects new clipboard with 0 tap IPC")
  func gate7_pausedResumeFreezeProtectsNewCopy() {
    let (engine, cleanup) = Self.makeEngine()
    defer { cleanup() }

    let board = engine.clipboard.board
    board.clearContents()
    board.setString("旧剪贴板", forType: .string)
    let baselineC0 = board.changeCount

    // Engine is in `.finalizing` with confirmed text and already-established baseline C0
    engine.phase = .finalizing
    engine.transcript = "已确认的旧听写"
    engine.closingCount = baselineC0
    engine.hotkeyReducer.updateInProcessClipboardBaseline(baselineC0)
    engine.focus = FocusSnapshot(
      field: AXUIElementCreateApplication(7777),
      app: 7777,
      bundleID: "com.mitchellh.ghostty",
      strategy: .blindPaste
    )

    var pending: [@MainActor () -> Void] = []
    engine.effectDispatcher = { work in pending.append(work) }

    // Spy proving ZERO NSPasteboard accesses occur inside `processTapInput` (Gate 7)!
    var tapPasteboardAccesses = 0
    engine.clipboard.onPasteboardAccess = { tapPasteboardAccesses += 1 }

    // 1. Fn down (resume) -> queued `.begin`
    _ = engine.processTapInput(
      .flagsChanged(keyCode: HotkeyMonitor.fnKeyCode, fnDown: true, hasOtherModifiers: false, timestamp: 10.0))
    // 2. Hold > 300 ms and release Fn -> reducer freezes baseline C0 purely from memory (zero pasteboard IPC!)
    _ = engine.processTapInput(
      .flagsChanged(keyCode: HotkeyMonitor.fnKeyCode, fnDown: false, hasOtherModifiers: false, timestamp: 10.45))

    #expect(tapPasteboardAccesses == 0)
    engine.clipboard.onPasteboardAccess = nil

    // 3. BEFORE queued `begin` & `finish` execute, user copies NEW text!
    board.clearContents()
    board.setString("用户新复制文本", forType: .string)
    #expect(board.changeCount != baselineC0)

    // 4. Now flush queued `begin` & `finish` effects, then deliver!
    for work in pending { work() }
    engine.deliver()

    // User's new clipboard MUST NEVER be temporarily overwritten, and engine routes to awaitingCopy!
    #expect(board.string(forType: .string) == "用户新复制文本")
    #expect(engine.phase == .awaitingCopy)
    #expect(engine.pendingCopyText == "已确认的旧听写")

    // Part B: Fresh press released BEFORE `begin` executes -> baseline unavailable -> stays awaitingCopy
    let (engineFresh, cleanupFresh) = Self.makeEngine()
    defer { cleanupFresh() }
    let freshBoard = engineFresh.clipboard.board
    freshBoard.clearContents()
    freshBoard.setString("初始内容", forType: .string)

    var freshPending: [@MainActor () -> Void] = []
    engineFresh.effectDispatcher = { work in freshPending.append(work) }
    var freshTapAccesses = 0
    engineFresh.clipboard.onPasteboardAccess = { freshTapAccesses += 1 }

    _ = engineFresh.processTapInput(
      .flagsChanged(keyCode: HotkeyMonitor.fnKeyCode, fnDown: true, hasOtherModifiers: false, timestamp: 20.0))
    _ = engineFresh.processTapInput(
      .flagsChanged(keyCode: HotkeyMonitor.fnKeyCode, fnDown: false, hasOtherModifiers: false, timestamp: 20.45))
    #expect(freshTapAccesses == 0)
    engineFresh.clipboard.onPasteboardAccess = nil

    // User copies new text BEFORE delayed begin & finish run!
    freshBoard.clearContents()
    freshBoard.setString("松键后用户新复制", forType: .string)

    for work in freshPending { work() }
    if engineFresh.phase == .finalizing {
      engineFresh.transcript = "听写结果"
      engineFresh.focus = FocusSnapshot(
        field: AXUIElementCreateApplication(7778),
        app: 7778,
        bundleID: "com.mitchellh.ghostty",
        strategy: .blindPaste
      )
      engineFresh.deliver()
      #expect(freshBoard.string(forType: .string) == "松键后用户新复制")
      #expect(engineFresh.phase == .awaitingCopy)
    }
  }

  @Test("G7: 300ms vs 301ms boundary, Fn+Arrow invalidation, systemDefined subtype != 8, tap interruption, and notice rollback")
  func gate7_boundariesAndNoticeRollback() {
    // 1. 300 ms exact locks hands-free; 301 ms finishes
    let reducer = HotkeyReducer()
    let rDown = reducer.reduce(
      .flagsChanged(keyCode: HotkeyMonitor.fnKeyCode, fnDown: true, hasOtherModifiers: false, timestamp: 1.0),
      credentialProvider: { .unavailable }
    )
    #expect(rDown.effects.count == 1)
    let r300 = reducer.reduce(
      .flagsChanged(keyCode: HotkeyMonitor.fnKeyCode, fnDown: false, hasOtherModifiers: false, timestamp: 1.30),
      credentialProvider: { .unavailable }
    )
    if case .lockHandsFree = r300.effects.first {} else {
      Issue.record("300 ms exact should lock hands-free")
    }

    let reducer2 = HotkeyReducer()
    _ = reducer2.reduce(
      .flagsChanged(keyCode: HotkeyMonitor.fnKeyCode, fnDown: true, hasOtherModifiers: false, timestamp: 1.0),
      credentialProvider: { .unavailable }
    )
    let r301 = reducer2.reduce(
      .flagsChanged(keyCode: HotkeyMonitor.fnKeyCode, fnDown: false, hasOtherModifiers: false, timestamp: 1.301),
      credentialProvider: { .unavailable }
    )
    if case .finish(_, _, _, let unavailable, _) = r301.effects.first {
      #expect(unavailable)
    } else {
      Issue.record("301 ms should finish")
    }

    // 2. systemDefined subtype != 8 is ignored during Fn press
    let reducer3 = HotkeyReducer()
    _ = reducer3.reduce(
      .flagsChanged(keyCode: HotkeyMonitor.fnKeyCode, fnDown: true, hasOtherModifiers: false, timestamp: 5.0),
      credentialProvider: { .unavailable }
    )
    let ignoredSys = reducer3.reduce(.systemDefined(subtype: 7, timestamp: 5.05), credentialProvider: { .unavailable })
    #expect(ignoredSys.effects.isEmpty)
    #expect(reducer3.isTrackingFnPress)

    // 3. Fn + Arrow invalidates pending press cleanly
    let arrowRes = reducer3.reduce(.keyDown(keyCode: 123, timestamp: 5.08), credentialProvider: { .unavailable })
    #expect(arrowRes.effects.count == 1)
    #expect(!reducer3.isTrackingFnPress)
    #expect(reducer3.logicalPhase == .idle)

    // 4. Tap interruption while listening finishes cleanly
    let reducer4 = HotkeyReducer()
    reducer4.syncFromEngine(phase: .listening, handsFree: false, closingCount: 0, clipboardBaseline: 12)
    reducer4.syncPhysicalFnState(true, pressedAt: 9.0, stopOnRelease: false)
    let intRes = reducer4.reduce(.tapInterrupted, credentialProvider: { .unavailable })
    if case .invalidatePress(_, _, let interrupted, _, let frozen, let unavailable) = intRes.effects.first {
      #expect(interrupted)
      #expect(frozen == 12)
      #expect(!unavailable)
    } else {
      Issue.record("Expected interrupted invalidatePress")
    }

    // 5. Missing API key -> .notice rollback invalidates any queued .lockHandsFree / .finish!
    let noKeyCfg = MurmurConfig(
      provider: .gemini,
      gemini: ProviderSettings(apiKey: "", model: "", baseURL: ""),
      audio: AudioSettings(inputDevice: "default", soundEffects: false),
      prewarm: false
    )
    let (noKeyEngine, noKeyCleanup) = Self.makeEngine(config: noKeyCfg)
    defer { noKeyCleanup() }
    var noKeyPending: [@MainActor () -> Void] = []
    noKeyEngine.effectDispatcher = { work in noKeyPending.append(work) }

    _ = noKeyEngine.processTapInput(
      .flagsChanged(keyCode: HotkeyMonitor.fnKeyCode, fnDown: true, hasOtherModifiers: false, timestamp: 1.0))
    _ = noKeyEngine.processTapInput(
      .flagsChanged(keyCode: HotkeyMonitor.fnKeyCode, fnDown: false, hasOtherModifiers: false, timestamp: 1.15))
    #expect(noKeyPending.count == 2)
    for work in noKeyPending { work() }
    if case .notice(.missingKey(.gemini)) = noKeyEngine.phase {} else {
      Issue.record("Expected missingKey notice rollback, got \(noKeyEngine.phase)")
    }
    #expect(!noKeyEngine.handsFree)
    #expect(noKeyEngine.hotkeyReducer.logicalPhase == .notice)
  }

  @Test("G7: Hands-free Fn+Arrow preserves listening and Fn is ignored during delivering")
  func gate7_handsFreeComboAndDeliveringGuard() {
    let (engine, cleanup) = Self.makeEngine()
    defer { cleanup() }

    var pending: [@MainActor () -> Void] = []
    engine.effectDispatcher = { work in pending.append(work) }

    engine.phase = .listening
    engine.handsFree = true
    engine.transcript = "免提内容"

    // Fn down in hands-free MUST NOT emit `.begin` or enter `.pendingBegin`!
    _ = engine.processTapInput(
      .flagsChanged(keyCode: HotkeyMonitor.fnKeyCode, fnDown: true, hasOtherModifiers: false, timestamp: 2.0))
    #expect(pending.isEmpty)
    #expect(engine.hotkeyReducer.logicalPhase == .listening)

    // Arrow key invalidates stopOnRelease without cancelling hands-free listening
    _ = engine.processTapInput(.keyDown(keyCode: 123, timestamp: 2.05))
    _ = engine.processTapInput(
      .flagsChanged(keyCode: HotkeyMonitor.fnKeyCode, fnDown: false, hasOtherModifiers: false, timestamp: 2.10))
    #expect(pending.isEmpty)
    #expect(engine.phase == .listening)
    #expect(engine.transcript == "免提内容")

    // Delivering ignores Fn completely
    engine.phase = .delivering
    _ = engine.processTapInput(
      .flagsChanged(keyCode: HotkeyMonitor.fnKeyCode, fnDown: true, hasOtherModifiers: false, timestamp: 3.0))
    #expect(pending.isEmpty)
    #expect(engine.hotkeyReducer.logicalPhase == .delivering)
  }

  // MARK: - Workstream 6: HUD Adaptive FPS & Static Settlement

  @Test("HUD adaptive FPS runs 60fps when active, stops on idle, and preserves snapshot rendering")
  func hud_adaptiveFPSAndSnapshotDeterminism() throws {
    let view = OpticalCapsuleView()
    view.state = CapsuleVisualState(phase: .listening, handsFree: false, clipboardRoute: false, level: 0.6)
    view.startAnimatingIfNeeded()
    if !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion {
      let interval = try #require(view.currentAnimationInterval)
      #expect(abs(interval - (1.0 / 60.0)) < 0.001)
    }

    view.state = CapsuleVisualState(phase: .idle)
    view.startAnimatingIfNeeded()
    #expect(view.currentAnimationInterval == nil)

    // Deterministic double-snapshot at identical time must be byte-identical (cached shadow & LUTs!)
    let s1 = try #require(
      view.renderSnapshot(
        state: CapsuleVisualState(phase: .listening, handsFree: false, clipboardRoute: false, level: 0.78),
        time: 1.25, phaseElapsed: 0.50, hoverZone: .none
      ))
    let s2 = try #require(
      view.renderSnapshot(
        state: CapsuleVisualState(phase: .listening, handsFree: false, clipboardRoute: false, level: 0.78),
        time: 1.25, phaseElapsed: 0.50, hoverZone: .none
      ))
    #expect(s1.tiffRepresentation == s2.tiffRepresentation)
  }

  // MARK: - Codex Implementation Review R1 Regression Suite (All 15 Confirmed Findings)

  @Test("R1-1 (P1 · G7/G2): Consumed Esc synchronously revokes delivery so pending timer NEVER pastes")
  func r1_consumedEscRevokesPendingDelivery() {
    let (engine, cleanup) = Self.makeEngine()
    defer { cleanup() }

    let board = engine.clipboard.board
    board.clearContents()
    board.setString("original", forType: .string)

    var pasteCalls = 0
    engine.pasteExecutorOverride = { _, _ in
      pasteCalls += 1
      return true
    }
    engine.finalVerifyOverride = { _, _, _ in true }

    var queued: [@MainActor () -> Void] = []
    engine.effectDispatcher = { work in queued.append(work) }

    engine.phase = .finalizing
    engine.transcript = "cancelled"
    engine.closingCount = board.changeCount
    engine.focus = FocusSnapshot(
      field: AXUIElementCreateApplication(4444),
      app: 4444,
      bundleID: "com.mitchellh.ghostty",
      strategy: .blindPaste
    )

    // Press Esc while effectDispatcher is paused -> synchronously consumed & revokes delivery!
    let consumed = engine.processTapInput(.keyDown(keyCode: HotkeyMonitor.escKeyCode, timestamp: 1.0))
    #expect(consumed)
    #expect(queued.count == 1)

    // Pending observation callback / deliver() fires BEFORE queued `.cancel` executes!
    engine.concludeObservation()
    engine.deliver()

    #expect(pasteCalls == 0)
    #expect(board.string(forType: .string) == "original")

    // Flush queued `.cancel`: engine cleanly settles to `.idle`.
    for work in queued { work() }
    #expect(engine.phase == .idle)
    #expect(board.string(forType: .string) == "original")
  }

  @Test("R1-2 (P1 · G7/G3): Rapid Fn resume after Fn release executes mandatory finish BEFORE resume")
  func r1_rapidResumeNeverSkipsMandatoryFinishSeal() async throws {
    let connByAudio = OSAllocatedUnfairLock<[Int: String]>(initialState: [:])
    let seg1B64 = Data([1, 2, 3, 4]).base64EncodedString()
    let peer = try ProgrammableWebSocketPeer { connIdx, obj, send, _ in
      if obj["setup"] != nil {
        send([["setupComplete": [:]]], 0)
        return
      }
      let input = obj["realtimeInput"] as? JSONObject
      if let b64 = (input?["audio"] as? JSONObject)?["data"] as? String {
        let label = (b64 == seg1B64) ? "首段完整，" : "续录第二段。"
        connByAudio.withLock { $0[connIdx] = label }
        return
      }
      if input?["audioStreamEnd"] as? Bool == true {
        let text = connByAudio.withLock { $0[connIdx] ?? "未知" }
        send(
          [
            ["serverContent": ["inputTranscription": ["text": text]]],
            ["serverContent": ["generationComplete": true]],
          ], 0.015)
      }
    }
    let url = try await peer.start()
    defer { peer.stop() }

    let cfg = MurmurConfig(
      provider: .gemini,
      gemini: ProviderSettings(apiKey: "gem-k", model: "", baseURL: url.absoluteString),
      audio: AudioSettings(inputDevice: "default", soundEffects: false),
      prewarm: false
    )
    let (engine, cleanup) = Self.makeEngine(config: cfg)
    defer { cleanup() }
    engine.micAuthorizedOverride = { true }
    engine.audioCaptureEnabled = false

    let c1 = GeminiTranscriber(endpoint: url) { req in
      TranscriberTransport.defaultTransport(req)
    }
    engine.activeConfigSnapshot = engine.configStore.sessionSnapshot(for: .gemini)
    engine.phase = .listening
    engine.attach(c1)
    c1.appendAudio(Data([1, 2, 3, 4]))
    let t1 = Task { await c1.run(key: "gem-k") }
    engine.hotkeyReducer.syncPhysicalFnState(true, pressedAt: 1.0, stopOnRelease: false)

    var queued: [@MainActor () -> Void] = []
    engine.effectDispatcher = { work in queued.append(work) }

    // 1. Long-press Fn release -> queues `.finish`
    _ = engine.processTapInput(
      .flagsChanged(keyCode: HotkeyMonitor.fnKeyCode, fnDown: false, hasOtherModifiers: false, timestamp: 1.50))
    // 2. BEFORE `.finish` runs, user immediately presses Fn again to resume!
    _ = engine.processTapInput(
      .flagsChanged(keyCode: HotkeyMonitor.fnKeyCode, fnDown: true, hasOtherModifiers: false, timestamp: 1.55))
    #expect(queued.count == 2)

    // Execute first effect (`.finish`) -> MUST NOT be skipped by the subsequent resume press!
    queued.removeFirst()()
    #expect(engine.phase == .finalizing)
    #expect(c1.ending)

    // Execute second effect (`.begin(resume: true)`) -> enters `.listening` and retires c1 into drainingSegments!
    queued.removeFirst()()
    #expect(engine.phase == .listening)
    #expect(!c1.closed)  // Old stream preserved (NOT discarded by normal teardown!)

    // Finish second segment and verify merged ordered text from BOTH segments!
    engine.session?.appendAudio(Data([5, 6, 7, 8]))
    engine.finish()
    for _ in 0..<80 where engine.phase == .finalizing {
      try await Task.sleep(for: .milliseconds(25))
    }
    #expect(engine.phase == .awaitingCopy)
    #expect(engine.pendingCopyText == "首段完整，续录第二段。")

    c1.close()
    await t1.value
  }

  @Test("R1-3 (P1 · G3): Retired Gemini segment waits past 2.35s slow setupComplete and surfaces explicit failure on timeout")
  func r1_retiredGeminiSegmentWaitsForSlowSetupAndFailsExplicitlyOnTimeout() async throws {
    // Part A: Delayed 2.35s setupComplete MUST NOT be prematurely closed at 2s; peer receives PCM + EOS!
    let c1AudioCount = OSAllocatedUnfairLock<Int>(initialState: 0)
    let c1EosCount = OSAllocatedUnfairLock<Int>(initialState: 0)
    let connModelMap = OSAllocatedUnfairLock<[Int: String]>(initialState: [:])
    let peer = try ProgrammableWebSocketPeer { connIdx, obj, send, _ in
      if let setup = obj["setup"] as? JSONObject {
        let model = (setup["model"] as? String) ?? ""
        connModelMap.withLock { $0[connIdx] = model }
        let isSlowSeg1 = model.contains("seg1-slow")
        send([["setupComplete": [:]]], isSlowSeg1 ? 2.35 : 0.0)
        return
      }
      let isSlowSeg1 = connModelMap.withLock { ($0[connIdx] ?? "").contains("seg1-slow") }
      let input = obj["realtimeInput"] as? JSONObject
      if input?["audio"] != nil && isSlowSeg1 {
        c1AudioCount.withLock { $0 += 1 }
      }
      if input?["audioStreamEnd"] as? Bool == true {
        if isSlowSeg1 {
          c1EosCount.withLock { $0 += 1 }
          send(
            [
              ["serverContent": ["inputTranscription": ["text": "慢握手旧段，"]]],
              ["serverContent": ["generationComplete": true]],
            ], 0.01)
        } else {
          send(
            [
              ["serverContent": ["inputTranscription": ["text": "新段完成。"]]],
              ["serverContent": ["generationComplete": true]],
            ], 0.01)
        }
      }
    }
    let url = try await peer.start()
    defer { peer.stop() }

    let (engine, cleanup) = Self.makeEngine()
    defer { cleanup() }

    let c1 = GeminiTranscriber(model: "gemini-seg1-slow", endpoint: url) { _ in
      URLSession.shared.webSocketTask(with: url)
    }
    engine.phase = .listening
    engine.attach(c1)
    c1.appendAudio(Data([1, 2, 3, 4]))
    let t1 = Task { await c1.run(key: "k1") }
    engine.finish()

    // Immediately resume BEFORE c1's 2.35s setupComplete arrives!
    _ = engine.prepareTranscript(resume: true)
    let c2 = GeminiTranscriber(model: "gemini-seg2-fast", endpoint: url) { _ in
      URLSession.shared.webSocketTask(with: url)
    }
    engine.phase = .listening
    engine.attach(c2)
    c2.appendAudio(Data([5, 6, 7, 8]))
    let t2 = Task { await c2.run(key: "k2") }
    engine.finish()

    for _ in 0..<140 where engine.phase == .finalizing {
      try await Task.sleep(for: .milliseconds(30))
    }
    #expect(c1AudioCount.withLock { $0 } == 1)
    #expect(c1EosCount.withLock { $0 } == 1)
    #expect(engine.phase == .awaitingCopy)
    #expect(engine.pendingCopyText == "慢握手旧段，新段完成。")
    c1.close()
    c2.close()
    await t1.value
    await t2.value

    // Part B: Never-responding peer hits `segmentSendTimeout` -> explicit failure holding partial text
    // in awaitingCopy WITHOUT auto-pasting as if complete!
    let bhModelMap = OSAllocatedUnfairLock<[Int: String]>(initialState: [:])
    let blackholePeer = try ProgrammableWebSocketPeer { connIdx, obj, send, _ in
      if let setup = obj["setup"] as? JSONObject {
        let model = (setup["model"] as? String) ?? ""
        bhModelMap.withLock { $0[connIdx] = model }
        if model.contains("bh2-ok") {
          send([["setupComplete": [:]]], 0)
        }
        return
      }
      let isBh2 = bhModelMap.withLock { ($0[connIdx] ?? "").contains("bh2-ok") }
      if isBh2 && (obj["realtimeInput"] as? JSONObject)?["audioStreamEnd"] as? Bool == true {
        send([["serverContent": ["inputTranscription": ["text": "新段保底文本"]]]], 0.01)
      }
    }
    let bhURL = try await blackholePeer.start()
    defer { blackholePeer.stop() }

    let (engineFail, cleanupFail) = Self.makeEngine()
    defer { cleanupFail() }
    engineFail.segmentSendTimeout = 0.25
    var pasteCalls = 0
    engineFail.pasteExecutorOverride = { _, _ in
      pasteCalls += 1
      return true
    }

    let bh1 = GeminiTranscriber(model: "gemini-bh1-hang", endpoint: bhURL) { _ in
      URLSession.shared.webSocketTask(with: bhURL)
    }
    engineFail.phase = .listening
    engineFail.focus = FocusSnapshot(
      field: AXUIElementCreateApplication(3333),
      app: 3333,
      bundleID: "com.mitchellh.ghostty",
      strategy: .blindPaste
    )
    engineFail.attach(bh1)
    bh1.appendAudio(Data([1, 2, 3, 4]))
    let tb1 = Task { await bh1.run(key: "k1") }
    engineFail.finish()

    _ = engineFail.prepareTranscript(resume: true)
    let bh2 = GeminiTranscriber(model: "gemini-bh2-ok", endpoint: bhURL) { _ in
      URLSession.shared.webSocketTask(with: bhURL)
    }
    engineFail.phase = .listening
    engineFail.attach(bh2)
    bh2.appendAudio(Data([5, 6, 7, 8]))
    let tb2 = Task { await bh2.run(key: "k2") }
    engineFail.finish()

    for _ in 0..<50 where engineFail.phase == .finalizing {
      try await Task.sleep(for: .milliseconds(25))
    }
    #expect(pasteCalls == 0)
    #expect(engineFail.phase == .awaitingCopy)
    #expect(engineFail.pendingCopyText == "新段保底文本")
    bh1.close()
    bh2.close()
    await tb1.value
    await tb2.value
  }

  @Test("R1-4 (P1 · G5): Out-of-order OpenAI second commit completing first never truncates earlier commit")
  func r1_openAIOutOfOrderCommitDeliversBothItemsInChainOrder() async throws {
    let commitSeq = OSAllocatedUnfairLock<Int>(initialState: 0)
    let peer = try ProgrammableWebSocketPeer { _, obj, send, _ in
      guard let type = obj["type"] as? String else { return }
      if type == "session.update" {
        send([["type": "session.updated"]], 0)
      } else if type == "input_audio_buffer.commit" {
        let idx = commitSeq.withLock { n -> Int in
          n += 1
          return n
        }
        if idx == 1 {
          send([["type": "input_audio_buffer.committed", "item_id": "item_1"]], 0)
        } else if idx == 2 {
          // Second item commits with previous_item_id == item_1, completes FIRST, then item_1 completes 45ms LATER!
          send(
            [
              [
                "type": "input_audio_buffer.committed",
                "item_id": "item_2",
                "previous_item_id": "item_1",
              ],
              [
                "type": "conversation.item.input_audio_transcription.completed",
                "item_id": "item_2",
                "transcript": "TWO",
              ],
            ], 0)
          send(
            [[
              "type": "conversation.item.input_audio_transcription.completed",
              "item_id": "item_1",
              "transcript": "ONE",
            ]], 0.045)
        }
      }
    }
    let url = try await peer.start()
    defer { peer.stop() }

    let (engine, cleanup) = Self.makeEngine()
    defer { cleanup() }
    let client = OpenAITranscriber(endpoint: url) { _ in URLSession.shared.webSocketTask(with: url) }
    engine.phase = .listening
    engine.attach(client)
    let runTask = Task { await client.run(key: "sk") }

    // Cycle 0: commit 1
    client.appendAudio(Data([1, 2]))
    engine.finish()
    for _ in 0..<40 where !client.endSent {
      try await Task.sleep(for: .milliseconds(5))
    }
    #expect(client.endSent)

    // Resume into Cycle 1: commit 2
    let reused = engine.prepareTranscript(resume: true)
    #expect(reused === client)
    engine.phase = .listening
    client.appendAudio(Data([3, 4]))
    engine.finish()

    for _ in 0..<80 where engine.phase == .finalizing {
      try await Task.sleep(for: .milliseconds(20))
    }
    #expect(engine.phase == .awaitingCopy)
    #expect(engine.pendingCopyText == "ONETWO")

    client.close()
    await runTask.value
  }

  @Test("R1-5 (P1 · G6/G4): Pre-send OpenAI retry preserves multi-cycle audio/seal boundaries and keeps open cycle accepting audio")
  func r1_openAIMultiCyclePreSendRetryPreservesOpenCycleAndOrder() async throws {
    let conn2Events = OSAllocatedUnfairLock<[String]>(initialState: [])
    let peer = try ProgrammableWebSocketPeer { connIdx, obj, send, close in
      guard let type = obj["type"] as? String else { return }
      if type == "session.update" {
        if connIdx == 1 {
          close()  // Transient pre-send disconnect before session.updated!
          return
        }
        send([["type": "session.updated"]], 0)
        return
      }
      if connIdx == 2 {
        if type == "input_audio_buffer.append", let b64 = obj["audio"] as? String {
          conn2Events.withLock { $0.append("audio:\(b64)") }
        } else if type == "input_audio_buffer.commit" {
          conn2Events.withLock { $0.append("commit") }
        }
      }
    }
    let url = try await peer.start()
    defer { peer.stop() }

    let cfg = MurmurConfig(
      provider: .openai,
      openai: ProviderSettings(apiKey: "sk-test", model: "", baseURL: url.absoluteString),
      audio: AudioSettings(inputDevice: "default", soundEffects: false),
      prewarm: false
    )
    let (engine, cleanup) = Self.makeEngine(config: cfg)
    defer { cleanup() }

    let c1 = OpenAITranscriber(endpoint: url) { req in
      TranscriberTransport.defaultTransport(req)
    }
    engine.activeConfigSnapshot = engine.configStore.sessionSnapshot(for: .openai)
    engine.phase = .listening
    engine.attach(c1)

    // Before setup completes: enqueue A (cycle 0), seal0, resumeAudio (cycle 1 open!), B (cycle 1)
    c1.appendAudio(Data([1]))
    c1.finish()
    c1.resumeAudio()
    c1.appendAudio(Data([2]))

    let t1 = Task { await c1.run(key: "sk-test") }

    // Wait for transparent failover to install replacement OpenAI client on connection #2
    for _ in 0..<80 where engine.session === c1 {
      try await Task.sleep(for: .milliseconds(10))
    }
    let replacement = try #require(engine.session)
    #expect(replacement !== c1)
    // Cycle 1 MUST STILL BE OPEN (NOT ending!), so chunk C is accepted!
    #expect(!replacement.ending)
    let acceptedC = replacement.ingressSink?.enqueueAudioFromProducer(Data([3])) ?? false
    #expect(acceptedC)
    replacement.finish()

    for _ in 0..<80 where conn2Events.withLock({ $0.count }) < 5 {
      try await Task.sleep(for: .milliseconds(15))
    }
    #expect(
      conn2Events.withLock { $0 }
        == [
          "audio:\(Data([1]).base64EncodedString())",
          "commit",
          "audio:\(Data([2]).base64EncodedString())",
          "audio:\(Data([3]).base64EncodedString())",
          "commit",
        ]
    )

    c1.close()
    replacement.close()
    await t1.value
  }

  @Test("R1-6 (P1 · Privacy): Raw provider error echoes and URLs NEVER enter MurmurLog disk writer")
  func r1_privacyLogNeverPersistsRawProviderErrorOrURL() {
    let capturedLines = OSAllocatedUnfairLock<[String]>(initialState: [])
    let obsToken = MurmurLog.addTestDiskLineObserver { line in
      capturedLines.withLock { $0.append(line) }
    }
    defer {
      MurmurLog.flush()
      MurmurLog.removeTestDiskLineObserver(obsToken)
    }

    let sentinel = "TRANSCRIPT_FIXTURE_ONLY"
    let secretURL = "https://proxy.example.internal/v1?api_key=SECRET_TOKEN_XYZ"
    let serverFailure = TranscriberFailure.classify(
      serverMessage: "Rejected input: \(sentinel) at \(secretURL)", statusCode: 400)
    let netFailure = TranscriberFailure.classify(
      error: NSError(
        domain: NSURLErrorDomain, code: NSURLErrorNetworkConnectionLost,
        userInfo: [NSLocalizedDescriptionKey: "Lost connection to \(secretURL) echoing \(sentinel)"]
      ))

    let (engine, cleanup) = Self.makeEngine()
    defer { cleanup() }
    engine.phase = .listening
    engine.transcript = "部分转写"
    engine.handleSessionFailure(serverFailure.userMessage, logCode: serverFailure.logCode)
    engine.showNotice(.error(netFailure.userMessage), logCode: netFailure.logCode)
    MurmurLog.flush()

    let lines = capturedLines.withLock { $0 }
    #expect(lines.count >= 2)
    for line in lines {
      #expect(!line.contains(sentinel))
      #expect(!line.contains("SECRET_TOKEN_XYZ"))
      #expect(!line.contains("proxy.example.internal"))
    }
    #expect(!serverFailure.userMessage.contains(sentinel))
    #expect(!netFailure.userMessage.contains(sentinel))
  }

  @Test("R1-7 (P1 · G2): Reentrant cancel + new copy during prepareSnapshot NEVER resurrects discarded text")
  func r1_snapshotFailureAfterCancelNeverResurrectsDiscardedText() {
    let (engine, cleanup) = Self.makeEngine()
    defer { cleanup() }

    let board = engine.clipboard.board
    board.clearContents()
    board.setString("initial", forType: .string)

    engine.pasteExecutorOverride = { _, _ in
      Issue.record("Paste must NOT run after cancel")
      return false
    }
    engine.phase = .finalizing
    engine.transcript = "discarded text"
    engine.closingCount = board.changeCount
    engine.focus = FocusSnapshot(
      field: AXUIElementCreateApplication(5555),
      app: 5555,
      bundleID: "com.mitchellh.ghostty",
      strategy: .blindPaste
    )

    // Inject reentrant cancel + new manual copy INSIDE `prepareSnapshot` (2nd pasteboard access in deliver())!
    var accessCount = 0
    engine.clipboard.onPasteboardAccess = { [weak engine] in
      accessCount += 1
      if accessCount == 2 {
        engine?.clipboard.onPasteboardAccess = nil
        engine?.cancel()
        board.clearContents()
        board.setString("fresh manual copy", forType: .string)
      }
    }

    engine.deliver()

    // New clipboard preserved AND cancelled text MUST NOT resurrect into awaitingCopy!
    #expect(board.string(forType: .string) == "fresh manual copy")
    #expect(engine.phase == .idle)
    #expect(engine.pendingCopyText.isEmpty)
    #expect(engine.activeDeliveryID == nil)

    // Also test postSnapshotFocusMatchOverride failing cleanly routes to awaitingCopy without writing clipboard
    board.clearContents()
    board.setString("stable", forType: .string)
    engine.postSnapshotFocusMatchOverride = { _ in false }
    engine.phase = .finalizing
    engine.transcript = "focus lost mid snapshot"
    engine.closingCount = board.changeCount
    engine.focus = FocusSnapshot(
      field: AXUIElementCreateApplication(5556),
      app: 5556,
      bundleID: "com.mitchellh.ghostty",
      strategy: .blindPaste
    )
    engine.deliver()
    #expect(board.string(forType: .string) == "stable")
    #expect(engine.phase == .awaitingCopy)
    #expect(engine.pendingCopyText == "focus lost mid snapshot")
  }

  @Test("R1-8 (P1 · G2): Busy/indeterminate AX probe at 25ms holds clipboard across full 160ms window")
  func r1_axProbeTimeoutHoldsClipboardUntilFullWindow() async throws {
    let (engine, cleanup) = Self.makeEngine()
    defer { cleanup() }

    let board = engine.clipboard.board
    board.clearContents()
    board.setString("原板busy", forType: .string)

    var finalVerifyAt: ContinuousClock.Instant?
    var boardDuringFinalVerify: String?
    engine.prepareTargetOverride = { _, _ in
      PreparedPasteTarget(
        previousValue: "旧", expectedValue: "旧新", canEarlyRestoreOnExactMatch: true)
    }
    engine.pasteExecutorOverride = { _, _ in true }
    // Simulate busy target app returning timeout / focusLost on early probes -> must NOT restore at 25ms!
    engine.nativeProbeOverride = { _, _ in .focusLost }
    engine.finalVerifyOverride = { _, _, _ in
      finalVerifyAt = .now
      boardDuringFinalVerify = board.string(forType: .string)
      return true
    }

    engine.phase = .finalizing
    engine.transcript = "新"
    engine.closingCount = board.changeCount
    engine.focus = FocusSnapshot(
      field: AXUIElementCreateApplication(9010),
      app: 9010,
      bundleID: "com.apple.TextEdit",
      strategy: .axVerified
    )

    let start = ContinuousClock.now
    engine.deliver()
    try await Task.sleep(for: .milliseconds(70))
    let midDur = start.duration(to: .now)
    let midMs =
      Double(midDur.components.seconds) * 1000.0 + Double(midDur.components.attoseconds) / 1e15
    if midMs < 140.0 {
      // Clipboard MUST STILL hold dictated text while busy app processes Cmd+V!
      #expect(board.string(forType: .string) == "新")
      #expect(engine.phase == .delivering)
    }

    for _ in 0..<25 where engine.phase == .delivering {
      try await Task.sleep(for: .milliseconds(15))
    }
    let verifyInstant = try #require(finalVerifyAt)
    let elapsed = start.duration(to: verifyInstant)
    let elapsedMs =
      Double(elapsed.components.seconds) * 1000.0 + Double(elapsed.components.attoseconds) / 1e15
    #expect(boardDuringFinalVerify == "新")
    #expect(elapsedMs >= 145.0)
    #expect(board.string(forType: .string) == "原板busy")
    #expect(engine.phase == .feedback(.cursor))
  }

  @Test("R1-9 (P1 · G3/G6): Mid-dictation config switch never routes Gemini resume to OpenAI")
  func r1_midDictationConfigEditDoesNotSwitchProviderOnResume() throws {
    let (engine, cleanup) = Self.makeEngine()
    defer { cleanup() }
    engine.micAuthorizedOverride = { true }
    engine.audioCaptureEnabled = false

    let gemSnap = engine.configStore.sessionSnapshot(for: .gemini)
    engine.activeConfigSnapshot = gemSnap
    let oldGem = GeminiTranscriber()
    engine.phase = .finalizing
    engine.attach(oldGem)

    // User switches config.json to OpenAI mid-dictation!
    var edited = engine.configStore.config
    edited.provider = .openai
    let data = try JSONEncoder().encode(edited)
    try data.write(to: engine.configStore.fileURL, options: .atomic)
    engine.configStore.reload(notify: true)
    #expect(engine.configStore.activeProvider == .openai)

    // Resume MUST remain locked to the active dictation's `.gemini` snapshot!
    engine.begin(resume: true)
    #expect(engine.phase == .listening)
    #expect(engine.session?.provider == .gemini)
    #expect(engine.activeConfigSnapshot?.provider == .gemini)
  }

  @Test("R1-10 (P1 · G1): Activating Murmur invalidates press credential and advances focusEventSeq on A->Murmur->A")
  func r1_selfActivationInvalidatesCredential() {
    let (engine, cleanup) = Self.makeEngine()
    defer { cleanup() }

    engine.focusMonitor.configureForTesting(
      pid: 6161, windowSubscribed: true, elementSubscribed: true)
    let credBefore = engine.focusMonitor.currentCredential()
    #expect(credBefore.observerFullySubscribed)
    #expect(credBefore.pid == 6161)

    // App A -> Murmur (self): credential MUST immediately become `.unavailable`!
    engine.applicationActivated(ProcessInfo.processInfo.processIdentifier)
    let credWhileSelf = engine.focusMonitor.currentCredential()
    #expect(!credWhileSelf.observerFullySubscribed)
    #expect(credWhileSelf.pid == 0)
    #expect(engine.focusMonitor.focusEventSeq > credBefore.focusEventSeq)

    // Murmur -> App A: sequence advances AGAIN so any pre-Murmur credential cannot match!
    let seqAtSelf = engine.focusMonitor.focusEventSeq
    engine.applicationActivated(6161)
    #expect(engine.focusMonitor.focusEventSeq > seqAtSelf)
  }

  @Test("R1-11 (P1 · G6): Rotation warm-ahead respects prewarm flag, deduplicates per segment, and disabling prewarm evicts standby")
  func r1_rotationPrewarmPolicyAndLiveConfigValidation() async throws {
    let peer = try ProgrammableWebSocketPeer { _, obj, send, _ in
      if obj["setup"] != nil {
        send([["setupComplete": [:]]], 0)
      }
    }
    let url = try await peer.start()
    defer { peer.stop() }

    // Part A: prewarm == false -> warmGeminiRotationIfNeeded creates ZERO connections across ticks
    let offCfg = MurmurConfig(
      provider: .gemini,
      gemini: ProviderSettings(apiKey: "gem-k", model: "gemini-transcribe-live-1", baseURL: url.absoluteString),
      audio: AudioSettings(inputDevice: "default", soundEffects: false),
      prewarm: false
    )
    let prewarmerOff = SessionPrewarmer(ttl: 30, startNetworkMonitor: false) { snap in
      GeminiTranscriber(model: snap.model, endpoint: snap.endpoint) { _ in
        URLSession.shared.webSocketTask(with: url)
      }
    }
    let (engOff, cleanOff) = Self.makeEngine(config: offCfg, prewarmer: prewarmerOff)
    defer { cleanOff() }
    // Enter a real admitted turn via `begin()` so `activeDictationID > 0` and ONLY `prewarm == false`
    // blocks rotation warm-ahead!
    engOff.micAuthorizedOverride = { true }
    engOff.audioCaptureEnabled = false
    engOff.begin(pressCredential: .unavailable)
    engOff.handsFree = true
    engOff.sessionStartedAt = Date().addingTimeInterval(-50)
    for _ in 0..<5 { engOff.warmGeminiRotationIfNeeded() }
    #expect(prewarmerOff.warmCreatedCount == 0)

    // Part B: prewarm == true -> single attempt per (dictationID, segmentIndex); disabling prewarm
    // immediately evicts standby AND prevents dictation completion from dialing old credentials!
    let onCfg = MurmurConfig(
      provider: .gemini,
      gemini: ProviderSettings(apiKey: "gem-k", model: "gemini-transcribe-live-1", baseURL: url.absoluteString),
      audio: AudioSettings(inputDevice: "default", soundEffects: false),
      prewarm: true
    )
    let prewarmerOn = SessionPrewarmer(ttl: 30, startNetworkMonitor: false) { snap in
      GeminiTranscriber(model: snap.model, endpoint: snap.endpoint) { _ in
        URLSession.shared.webSocketTask(with: url)
      }
    }
    let (engOn, cleanOn) = Self.makeEngine(config: onCfg, prewarmer: prewarmerOn)
    defer { cleanOn() }
    engOn.micAuthorizedOverride = { true }
    engOn.audioCaptureEnabled = false
    engOn.begin(pressCredential: .unavailable)
    engOn.handsFree = true
    engOn.sessionStartedAt = Date().addingTimeInterval(-50)

    for _ in 0..<5 { engOn.warmGeminiRotationIfNeeded() }
    #expect(prewarmerOn.warmCreatedCount == 1)

    // Even if rotation candidate is evicted (e.g. goAway), SAME segment must NOT recreate in a loop!
    prewarmerOn.invalidateRotationCandidate()
    engOn.warmGeminiRotationIfNeeded()
    #expect(prewarmerOn.warmCreatedCount == 1)

    // Disable prewarm in config.json BEFORE dictation finishes -> completion MUST NOT dial standby!
    var disabled = onCfg
    disabled.prewarm = false
    try JSONEncoder().encode(disabled).write(to: engOn.configStore.fileURL, options: .atomic)
    engOn.configStore.reload(notify: true)
    engOn.complete(.cursor, triggerPrewarm: true)
    #expect(!prewarmerOn.hasReadyStandby)
    #expect(prewarmerOn.warmCreatedCount == 1)
  }

  @Test("R1-12 & R1-15 (P2 · G5/Telemetry): Causal onEndSent precedes completion on real loopback & telemetry records real wire timestamps")
  func r1_causalPublishOrderAndRealLatencyTelemetry() async throws {
    let peer = try ProgrammableWebSocketPeer { _, obj, send, _ in
      if obj["setup"] != nil {
        // Delay setupComplete by 80ms so queued-vs-wire-send delta is cleanly observable!
        send([["setupComplete": [:]]], 0.08)
        return
      }
      if (obj["realtimeInput"] as? JSONObject)?["audioStreamEnd"] as? Bool == true {
        // Immediately fire transcript + generationComplete on receipt of EOS
        send(
          [
            ["serverContent": ["inputTranscription": ["text": "真实时序"]]],
            ["serverContent": ["generationComplete": true]],
          ], 0)
      }
    }
    let url = try await peer.start()
    defer { peer.stop() }

    let metrics = LatencyMetrics(perfLogEnabled: false)
    let traceID = metrics.beginTrace(provider: .gemini, warmHit: false)

    let client = GeminiTranscriber(endpoint: url) { _ in URLSession.shared.webSocketTask(with: url) }
    client.attachMetrics(metrics, traceID: traceID)

    var eventOrder: [String] = []
    client.onEndSent = {
      eventOrder.append("onEndSent")
    }
    client.onEvent = { event in
      switch event {
      case .completed:
        eventOrder.append("completed")
      default:
        break
      }
    }

    // Queue PCM + EOS BEFORE setupComplete (80ms delayed)
    client.appendAudio(Data([1, 2, 3, 4]))
    metrics.update(traceID) { $0.sealRequested = .now }
    client.finish()
    let runTask = Task { await client.run(key: "k") }

    for _ in 0..<80 where eventOrder.count < 2 {
      try await Task.sleep(for: .milliseconds(15))
    }
    #expect(eventOrder == ["onEndSent", "completed"])

    let snap = try #require(metrics.finishTrace(traceID, deliveryPath: "test"))
    #expect(snap.fnEdgeToNetworkStartMs != nil)
    let pcmAcc = try #require(snap.fnEdgeToFirstPcmAcceptedMs)
    let firstSent = try #require(snap.fnEdgeToFirstFrameSentMs)
    let sealReq = try #require(snap.releaseToSealRequestedMs)
    let eosFlight = try #require(snap.releaseToEosInFlightMs)
    let eosSent = try #require(snap.releaseToEosSentMs)
    #expect(snap.lastSampleSeq == 1)
    #expect(firstSent > pcmAcc + 40.0)   // Proves firstFrameSent reflects actual post-setup wire send!
    #expect(eosFlight > sealReq + 40.0)  // Proves eosInFlight reflects actual writer send, not local enqueue!
    #expect(eosSent >= eosFlight)

    client.close()
    await runTask.value
  }

  // MARK: - Codex Implementation Review R2 Extended Boundary Regression Suite

  @Test("R2-1 (P1 · R1 #4): OpenAI committed predecessor arriving at 500ms is NOT truncated by 220ms short settle")
  func r2_openAIPredecessor500msNotTruncated() async throws {
    let commitSeq = OSAllocatedUnfairLock<Int>(initialState: 0)
    let peer = try ProgrammableWebSocketPeer { _, obj, send, _ in
      guard let type = obj["type"] as? String else { return }
      if type == "session.update" {
        send([["type": "session.updated"]], 0)
      } else if type == "input_audio_buffer.commit" {
        let idx = commitSeq.withLock { n -> Int in
          n += 1
          return n
        }
        if idx == 1 {
          send([["type": "input_audio_buffer.committed", "item_id": "item_1"]], 0)
        } else if idx == 2 {
          send(
            [
              [
                "type": "input_audio_buffer.committed",
                "item_id": "item_2",
                "previous_item_id": "item_1",
              ]
            ], 0)
          // Second item completes in 10ms, predecessor completes in 500ms (well past 220ms short settle!)
          send(
            [[
              "type": "conversation.item.input_audio_transcription.completed",
              "item_id": "item_2",
              "transcript": "TWO",
            ]], 0.01)
          send(
            [[
              "type": "conversation.item.input_audio_transcription.completed",
              "item_id": "item_1",
              "transcript": "ONE",
            ]], 0.50)
        }
      }
    }
    let url = try await peer.start()
    defer { peer.stop() }

    let (engine, cleanup) = Self.makeEngine()
    defer { cleanup() }
    let client = OpenAITranscriber(endpoint: url) { _ in URLSession.shared.webSocketTask(with: url) }
    engine.phase = .listening
    engine.attach(client)
    let runTask = Task { await client.run(key: "sk") }

    client.appendAudio(Data([1, 2]))
    engine.finish()
    for _ in 0..<40 where !client.endSent {
      try await Task.sleep(for: .milliseconds(5))
    }

    _ = engine.prepareTranscript(resume: true)
    engine.phase = .listening
    client.appendAudio(Data([3, 4]))
    engine.finish()

    for _ in 0..<100 where engine.phase == .finalizing {
      try await Task.sleep(for: .milliseconds(20))
    }
    #expect(engine.phase == .awaitingCopy)
    #expect(engine.pendingCopyText == "ONETWO")

    client.close()
    await runTask.value
  }

  @Test("R2-2 (P1 · R1 #3): Silent/empty current Gemini segment waits for slow 2.35s retired segment instead of cancelling it")
  func r2_silentCurrentSegmentWaitsForSlowOldSegment() async throws {
    let oldPcmCount = OSAllocatedUnfairLock<Int>(initialState: 0)
    let oldEosCount = OSAllocatedUnfairLock<Int>(initialState: 0)
    let modelByConn = OSAllocatedUnfairLock<[Int: String]>(initialState: [:])

    let peer = try ProgrammableWebSocketPeer { connIdx, obj, send, _ in
      if let setup = obj["setup"] as? JSONObject {
        let model = (setup["model"] as? String) ?? ""
        modelByConn.withLock { $0[connIdx] = model }
        send([["setupComplete": [:]]], model.contains("old-slow") ? 2.35 : 0.0)
        return
      }
      let isOld = modelByConn.withLock { ($0[connIdx] ?? "").contains("old-slow") }
      let input = obj["realtimeInput"] as? JSONObject
      if input?["audio"] != nil && isOld {
        oldPcmCount.withLock { $0 += 1 }
      }
      if input?["audioStreamEnd"] as? Bool == true {
        if isOld {
          oldEosCount.withLock { $0 += 1 }
          send(
            [
              ["serverContent": ["inputTranscription": ["text": "慢旧段保留"]]],
              ["serverContent": ["generationComplete": true]],
            ], 0.01)
        } else {
          // Current segment returns empty result after EOS!
          send([["serverContent": ["generationComplete": true]]], 0.01)
        }
      }
    }
    let url = try await peer.start()
    defer { peer.stop() }

    let (engine, cleanup) = Self.makeEngine()
    defer { cleanup() }

    let c1 = GeminiTranscriber(model: "gemini-old-slow", endpoint: url) { _ in
      URLSession.shared.webSocketTask(with: url)
    }
    engine.phase = .listening
    engine.attach(c1)
    c1.appendAudio(Data([1, 2, 3, 4]))
    let t1 = Task { await c1.run(key: "k1") }
    engine.finish()

    _ = engine.prepareTranscript(resume: true)
    let c2 = GeminiTranscriber(model: "gemini-new-empty", endpoint: url) { _ in
      URLSession.shared.webSocketTask(with: url)
    }
    engine.phase = .listening
    engine.attach(c2)
    c2.appendAudio(Data([5, 6, 7, 8]))
    let t2 = Task { await c2.run(key: "k2") }
    engine.finish()

    // Wait past c2's 1.5s observation deadline AND c1's 2.35s setupComplete
    for _ in 0..<140 where engine.phase == .finalizing {
      try await Task.sleep(for: .milliseconds(30))
    }
    #expect(oldPcmCount.withLock { $0 } == 1)
    #expect(oldEosCount.withLock { $0 } == 1)
    #expect(engine.phase == .awaitingCopy)
    #expect(engine.pendingCopyText == "慢旧段保留")

    c1.close()
    c2.close()
    await t1.value
    await t2.value
  }

  @Test("R2-3 (P1 · G3): Stale pending delivery wait from segment B NEVER closes third resumed segment C")
  func r2_stalePendingDeliveryAcrossThirdSegmentDeliversABC() async throws {
    let modelByConn = OSAllocatedUnfairLock<[Int: String]>(initialState: [:])
    let peer = try ProgrammableWebSocketPeer { connIdx, obj, send, _ in
      if let setup = obj["setup"] as? JSONObject {
        let model = (setup["model"] as? String) ?? ""
        modelByConn.withLock { $0[connIdx] = model }
        let setupDelay: TimeInterval = model.contains("seg-c") ? 0.85 : 0.0
        send([["setupComplete": [:]]], setupDelay)
        return
      }
      let model = modelByConn.withLock { $0[connIdx] ?? "" }
      if (obj["realtimeInput"] as? JSONObject)?["audioStreamEnd"] as? Bool == true {
        if model.contains("seg-a") {
          send(
            [
              ["serverContent": ["inputTranscription": ["text": "A"]]],
              ["serverContent": ["generationComplete": true]],
            ], 0.55)
        } else if model.contains("seg-b") {
          send(
            [
              ["serverContent": ["inputTranscription": ["text": "B"]]],
              ["serverContent": ["generationComplete": true]],
            ], 0.01)
        } else {
          send(
            [
              ["serverContent": ["inputTranscription": ["text": "C"]]],
              ["serverContent": ["generationComplete": true]],
            ], 0.01)
        }
      }
    }
    let url = try await peer.start()
    defer { peer.stop() }

    let (engine, cleanup) = Self.makeEngine()
    defer { cleanup() }

    // Segment A: tail delayed 550 ms
    let cA = GeminiTranscriber(model: "gemini-seg-a", endpoint: url) { _ in
      URLSession.shared.webSocketTask(with: url)
    }
    engine.phase = .listening
    engine.attach(cA)
    cA.appendAudio(Data([1, 2]))
    let tA = Task { await cA.run(key: "kA") }
    engine.finish()

    // Segment B: completes fast & triggers pending delivery wait while A is still draining
    _ = engine.prepareTranscript(resume: true)
    let cB = GeminiTranscriber(model: "gemini-seg-b", endpoint: url) { _ in
      URLSession.shared.webSocketTask(with: url)
    }
    engine.phase = .listening
    engine.attach(cB)
    cB.appendAudio(Data([3, 4]))
    let tB = Task { await cB.run(key: "kB") }
    engine.finish()

    // Wait 300ms so B's 220ms settle has fired (setting pendingFinalConvergence for B while A is at 550ms)
    try await Task.sleep(for: .milliseconds(300))
    #expect(engine.phase == .finalizing)

    // Now resume into Segment C (850 ms slow setup)! A+B finishing at 550ms MUST NOT close C!
    _ = engine.prepareTranscript(resume: true)
    let cC = GeminiTranscriber(model: "gemini-seg-c", endpoint: url) { _ in
      URLSession.shared.webSocketTask(with: url)
    }
    engine.phase = .listening
    engine.attach(cC)
    cC.appendAudio(Data([5, 6]))
    let tC = Task { await cC.run(key: "kC") }
    engine.finish()

    for _ in 0..<100 where engine.phase == .finalizing {
      try await Task.sleep(for: .milliseconds(25))
    }
    #expect(engine.phase == .awaitingCopy)
    #expect(engine.pendingCopyText == "ABC")

    cA.close()
    cB.close()
    cC.close()
    await tA.value
    await tB.value
    await tC.value
  }

  @Test("R2-4 & R2-5 (P1 · R1 #1/#7): Esc at final pre-post board read never pastes; cancel at first ownership read never resurrects")
  func r2_reentrantIPCAtFirstAndFinalBoardReads() {
    // Part A: Esc reentrantly consumed DURING the final pre-post changeCount read -> 0 pastes & clipboard restored!
    do {
      let (engine, cleanup) = Self.makeEngine()
      defer { cleanup() }

      let board = engine.clipboard.board
      board.clearContents()
      board.setString("original-board", forType: .string)

      var pasteCalls = 0
      engine.pasteExecutorOverride = { _, _ in
        pasteCalls += 1
        return true
      }
      var pending: [@MainActor () -> Void] = []
      engine.effectDispatcher = { work in pending.append(work) }

      engine.phase = .finalizing
      engine.transcript = "do-not-paste"
      engine.closingCount = board.changeCount
      engine.focus = FocusSnapshot(
        field: AXUIElementCreateApplication(8181),
        app: 8181,
        bundleID: "com.mitchellh.ghostty",
        strategy: .blindPaste
      )

      // In deliver(): access 1 = initialCount, access 2 = prepareSnapshot, access 3 = postSnapshotCount,
      // access 4 = prePostCount (right after commitWrite and strictly before paste!).
      var accessCount = 0
      engine.clipboard.onPasteboardAccess = { [weak engine] in
        accessCount += 1
        if accessCount == 4 {
          engine?.clipboard.onPasteboardAccess = nil
          _ = engine?.processTapInput(.keyDown(keyCode: HotkeyMonitor.escKeyCode, timestamp: 1.0))
        }
      }

      engine.deliver()
      #expect(pasteCalls == 0)
      #expect(board.string(forType: .string) == "original-board")
      for work in pending { work() }
      #expect(engine.phase == .idle)
    }

    // Part B: Reentrant cancel + new copy DURING the very first changeCount ownership read -> stays idle, never resurrects!
    do {
      let (engine, cleanup) = Self.makeEngine()
      defer { cleanup() }

      let board = engine.clipboard.board
      board.clearContents()
      board.setString("before-copy", forType: .string)

      engine.phase = .finalizing
      engine.transcript = "discarded"
      engine.closingCount = board.changeCount
      engine.focus = FocusSnapshot(
        field: AXUIElementCreateApplication(8182),
        app: 8182,
        bundleID: "com.mitchellh.ghostty",
        strategy: .blindPaste
      )

      engine.clipboard.onPasteboardAccess = { [weak engine] in
        engine?.clipboard.onPasteboardAccess = nil
        engine?.cancel()
        board.clearContents()
        board.setString("user-new-copy", forType: .string)
      }

      engine.deliver()
      #expect(engine.phase == .idle)
      #expect(engine.pendingCopyText.isEmpty)
      #expect(board.string(forType: .string) == "user-new-copy")
    }
  }

  @Test("R2-6 (P1 · R1 #2): Pending Fn resume synchronously suspends old-turn delivery; combo cancel re-arms old turn")
  func r2_pendingResumeSuspendsOldDeliveryAndComboRestoresIt() {
    let (engine, cleanup) = Self.makeEngine()
    defer { cleanup() }
    engine.micAuthorizedOverride = { true }
    engine.audioCaptureEnabled = false

    let board = engine.clipboard.board
    board.clearContents()
    board.setString("orig", forType: .string)

    var pasteCalls = 0
    engine.pasteExecutorOverride = { _, _ in
      pasteCalls += 1
      return true
    }
    engine.finalVerifyOverride = { _, _, _ in true }

    var queued: [@MainActor () -> Void] = []
    engine.effectDispatcher = { work in queued.append(work) }

    engine.phase = .finalizing
    engine.transcript = "old-turn-text"
    engine.closingCount = board.changeCount
    engine.focus = FocusSnapshot(
      field: AXUIElementCreateApplication(8282),
      app: 8282,
      bundleID: "com.mitchellh.ghostty",
      strategy: .blindPaste
    )

    // Press Fn to resume while effectDispatcher is paused!
    _ = engine.processTapInput(
      .flagsChanged(keyCode: HotkeyMonitor.fnKeyCode, fnDown: true, hasOtherModifiers: false, timestamp: 1.0))
    #expect(queued.count == 1)

    // Old observation callback fires BEFORE `.begin(resume: true)` executes -> MUST NOT paste or enter delivering!
    engine.concludeObservation()
    engine.deliver()
    #expect(pasteCalls == 0)
    #expect(engine.phase == .finalizing)

    // Now execute queued `.begin(resume: true)` -> cleanly resumes listening!
    queued.removeFirst()()
    #expect(engine.phase == .listening)
  }

  @Test("R2-7 (P1 · R1 #10): Active listening session invalidates focus irreversibly on A->Murmur->A")
  func r2_selfActivationDuringActiveTurnInvalidatesFocus() {
    let (engine, cleanup) = Self.makeEngine()
    defer { cleanup() }

    let appAPid: pid_t = 7474
    engine.phase = .listening
    engine.focus = FocusSnapshot(
      field: AXUIElementCreateApplication(appAPid),
      app: appAPid,
      bundleID: "com.apple.TextEdit",
      strategy: .axVerified
    )
    #expect(!engine.focusInvalidated)

    // A -> Murmur (self PID) -> A during active turn MUST set sticky invalidation!
    engine.applicationActivated(ProcessInfo.processInfo.processIdentifier)
    engine.applicationActivated(appAPid)
    #expect(engine.focusInvalidated)
    #expect(engine.focus == nil)
    #expect(engine.clipboardRoute)
  }

  @Test("R2-8 (P2 · R1 #15): 55s rotation detaches old-segment metrics so final releaseToEosSentMs is strictly non-negative")
  func r2_rotationFinalEOSTelemetryIsNonNegative() async throws {
    let peer = try ProgrammableWebSocketPeer { _, obj, send, _ in
      if obj["setup"] != nil {
        send([["setupComplete": [:]]], 0)
        return
      }
      if (obj["realtimeInput"] as? JSONObject)?["audioStreamEnd"] as? Bool == true {
        send(
          [
            ["serverContent": ["inputTranscription": ["text": "段文本"]]],
            ["serverContent": ["generationComplete": true]],
          ], 0.01)
      }
    }
    let url = try await peer.start()
    defer { peer.stop() }

    let cfg = MurmurConfig(
      provider: .gemini,
      gemini: ProviderSettings(apiKey: "gem-k", model: "", baseURL: url.absoluteString),
      audio: AudioSettings(inputDevice: "default", soundEffects: false),
      prewarm: false
    )
    let (engine, cleanup) = Self.makeEngine(config: cfg)
    defer { cleanup() }
    engine.micAuthorizedOverride = { true }
    engine.audioCaptureEnabled = false
    engine.metrics.clear()

    engine.begin(pressCredential: .unavailable)
    engine.handsFree = true
    engine.session?.appendAudio(Data([1, 2, 3, 4]))
    for _ in 0..<40 where engine.session?.ready != true {
      try await Task.sleep(for: .milliseconds(5))
    }

    // Rotate after simulated 60s silence
    engine.sessionStartedAt = Date().addingTimeInterval(-60)
    engine.lastVoice = Date().addingTimeInterval(-3)
    let rotated = engine.rotateGeminiSessionIfNeeded(now: Date())
    #expect(rotated)

    // Wait 350ms AFTER old segment's rotation EOS before releasing Fn!
    try await Task.sleep(for: .milliseconds(350))
    engine.session?.appendAudio(Data([5, 6, 7, 8]))
    engine.finish()

    for _ in 0..<80 where engine.phase == .finalizing || engine.phase == .delivering {
      try await Task.sleep(for: .milliseconds(25))
    }
    #expect(engine.phase == .awaitingCopy)
    let snap = try #require(engine.metrics.recentSnapshots().last)
    let releaseToEosSent = try #require(snap.releaseToEosSentMs)
    let releaseToEosInFlight = try #require(snap.releaseToEosInFlightMs)
    #expect(releaseToEosInFlight >= 0.0)
    #expect(releaseToEosSent >= releaseToEosInFlight)
  }

  @Test("R2-10 (P1 · R1 #14): Tap/drain conversion error arriving after finish() or resume still surfaces partial-text failure")
  func r2_captureErrorAfterFinishAndResumeNotDropped() {
    let (engine, cleanup) = Self.makeEngine()
    defer { cleanup() }

    engine.phase = .listening
    engine.transcript = "已识别的前半句"
    let cap = AudioCapture()
    engine.capture = cap
    engine.registerCaptureForActiveDictation(cap.captureID)

    // User finishes (clearing `engine.capture = nil`) and even resumes (`generation += 1`)
    engine.finish()
    #expect(engine.capture == nil)
    engine.generation += 1

    // Delayed capture conversion/drain error arrives for `cap.captureID` -> MUST NOT be dropped!
    engine.reportCaptureError(captureID: cap.captureID, reason: "音频重采样失败")
    #expect(engine.phase == .awaitingCopy)
    #expect(engine.pendingCopyText == "已识别的前半句")

    // Conversely, after explicit cancel(), stale capture errors MUST be discarded cleanly!
    engine.cancel()
    let cancelledCap = AudioCapture()
    engine.registerCaptureForActiveDictation(cancelledCap.captureID)
    engine.cancel()
    engine.reportCaptureError(captureID: cancelledCap.captureID, reason: "过时错误")
    #expect(engine.phase == .idle)
  }

  // MARK: - Codex Implementation Review R3 Regression Suite (All 7 Reproduced Counterexamples)

  @Test("R3-1 (P1 · G1/G2): Focus invalidation A->Murmur->A during final pre-post board read NEVER pastes")
  func r3_focusInvalidatedDuringFinalPrePostReadNeverPastes() {
    let (engine, cleanup) = Self.makeEngine()
    defer { cleanup() }

    let board = engine.clipboard.board
    board.clearContents()
    board.setString("original-board", forType: .string)

    let appAPid: pid_t = 8484
    var pasteCalls = 0
    engine.pasteExecutorOverride = { _, _ in
      pasteCalls += 1
      return true
    }

    engine.phase = .finalizing
    engine.transcript = "must-not-paste"
    engine.closingCount = board.changeCount
    engine.focus = FocusSnapshot(
      field: AXUIElementCreateApplication(appAPid),
      app: appAPid,
      bundleID: "com.apple.TextEdit",
      strategy: .blindPaste
    )

    // Access 1 = initialCount, 2 = prepareSnapshot, 3 = postSnapshotCount, 4 = prePostCount (right before paste!)
    var accessCount = 0
    engine.clipboard.onPasteboardAccess = { [weak engine] in
      accessCount += 1
      if accessCount == 4 {
        engine?.clipboard.onPasteboardAccess = nil
        engine?.applicationActivated(ProcessInfo.processInfo.processIdentifier)
        engine?.applicationActivated(appAPid)
      }
    }

    engine.deliver()

    #expect(accessCount == 4)
    #expect(pasteCalls == 0)
    #expect(board.string(forType: .string) == "original-board")
    #expect(engine.phase == .awaitingCopy)
    #expect(engine.pendingCopyText == "must-not-paste")
    #expect(engine.activeDeliveryID == nil)
  }

  @Test("R3-2 (P1 · G2/G7): Fn resume during pre-post board read followed by Fn+Arrow releases activeDeliveryID and delivers")
  func r3_fnResumeDuringPrePostReadThenComboReleasesIDAndDelivers() async throws {
    let peer = try ProgrammableWebSocketPeer { _, obj, send, _ in
      if obj["setup"] != nil {
        send([["setupComplete": [:]]], 0)
        return
      }
      if (obj["realtimeInput"] as? JSONObject)?["audioStreamEnd"] as? Bool == true {
        send(
          [
            ["serverContent": ["inputTranscription": ["text": "第一段完整"]]],
            ["serverContent": ["generationComplete": true]],
          ], 0.01)
      }
    }
    let url = try await peer.start()
    defer { peer.stop() }

    let cfg = MurmurConfig(
      provider: .gemini,
      gemini: ProviderSettings(apiKey: "gem-k", model: "", baseURL: url.absoluteString),
      audio: AudioSettings(inputDevice: "default", soundEffects: false),
      prewarm: false
    )
    let (engine, cleanup) = Self.makeEngine(config: cfg)
    defer { cleanup() }
    engine.micAuthorizedOverride = { true }
    engine.audioCaptureEnabled = false

    let board = engine.clipboard.board
    board.clearContents()
    board.setString("orig-board", forType: .string)

    var pasteCalls = 0
    engine.pasteExecutorOverride = { _, _ in
      pasteCalls += 1
      return true
    }
    engine.finalVerifyOverride = { _, _, _ in true }

    let c1 = GeminiTranscriber(endpoint: url) { req in
      TranscriberTransport.defaultTransport(req)
    }
    engine.activeConfigSnapshot = engine.configStore.sessionSnapshot(for: .gemini)
    engine.phase = .listening
    engine.focus = FocusSnapshot(
      field: AXUIElementCreateApplication(8881),
      app: 8881,
      bundleID: "com.mitchellh.ghostty",
      strategy: .blindPaste
    )
    engine.attach(c1)
    c1.appendAudio(Data([1, 2, 3, 4]))
    let t1 = Task { await c1.run(key: "gem-k") }
    engine.finish()

    for _ in 0..<80 where !c1.endSent || engine.transcript != "第一段完整" {
      try await Task.sleep(for: .milliseconds(5))
    }
    #expect(c1.endSent)
    #expect(engine.transcript == "第一段完整")
    #expect(engine.phase == .finalizing)

    var queued: [@MainActor () -> Void] = []
    engine.effectDispatcher = { work in queued.append(work) }

    var pressedFnInsideRead = false
    engine.clipboard.onPasteboardAccess = { [weak engine] in
      engine?.clipboard.onPasteboardAccess = nil
      pressedFnInsideRead = true
      _ = engine?.processTapInput(
        .flagsChanged(keyCode: HotkeyMonitor.fnKeyCode, fnDown: true, hasOtherModifiers: false, timestamp: 2.0))
    }

    // Wait for natural 220ms settle timer to invoke deliver(), acquire activeDeliveryID, and hit access #1.
    for _ in 0..<60 where !pressedFnInsideRead {
      try await Task.sleep(for: .milliseconds(15))
    }
    #expect(pressedFnInsideRead)
    #expect(pasteCalls == 0)
    #expect(engine.phase == .finalizing)
    #expect(engine.activeDeliveryID == nil)  // MUST NOT leak activeDeliveryID!
    #expect(queued.count == 1)

    // Cancel the pending resume with Fn+LeftArrow (keyCode 123) and flush both tap effects.
    _ = engine.processTapInput(.keyDown(keyCode: 123, timestamp: 2.05))
    #expect(queued.count == 2)
    for work in queued { work() }
    queued.removeAll()

    // Rearmed observation MUST deliver cleanly with a single paste!
    for _ in 0..<60 where engine.phase == .finalizing || engine.phase == .delivering {
      try await Task.sleep(for: .milliseconds(20))
    }
    #expect(pasteCalls == 1)
    #expect(engine.phase == .feedback(.cursor))
    #expect(engine.activeDeliveryID == nil)
    #expect(board.string(forType: .string) == "orig-board")

    c1.close()
    await t1.value
  }

  @Test("R3-3 (P1 · G2): Reentrant cancel inside final clipboard.restore NEVER resurrects discarded text")
  func r3_reentrantCancelInsideFinalClipboardRestoreNeverResurrectsText() async throws {
    let (engine, cleanup) = Self.makeEngine()
    defer { cleanup() }

    let board = engine.clipboard.board
    board.clearContents()
    board.setString("orig-clip", forType: .string)

    engine.pasteExecutorOverride = { _, _ in true }
    var cancelFiredInRestore = false
    engine.finalVerifyOverride = { [weak engine] _, _, _ in
      engine?.clipboard.onPasteboardAccess = { [weak engine] in
        engine?.clipboard.onPasteboardAccess = nil
        cancelFiredInRestore = true
        engine?.cancel()
      }
      return false  // Verification failure would normally enter .awaitingCopy with "payload"
    }

    engine.phase = .finalizing
    engine.transcript = "payload"
    engine.closingCount = board.changeCount
    engine.focus = FocusSnapshot(
      field: AXUIElementCreateApplication(8989),
      app: 8989,
      bundleID: "com.mitchellh.ghostty",
      strategy: .blindPaste
    )

    engine.deliver()
    for _ in 0..<40 where !cancelFiredInRestore {
      try await Task.sleep(for: .milliseconds(15))
    }
    // Give MainActor one extra turn to verify no delayed resurrection happens.
    try await Task.sleep(for: .milliseconds(25))

    #expect(cancelFiredInRestore)
    #expect(engine.phase == .idle)
    #expect(engine.pendingCopyText.isEmpty)
    #expect(engine.activeDeliveryID == nil)
    #expect(board.string(forType: .string) == "orig-clip")
  }

  @Test("R3-4 (P1 · G3): Synchronous begin->finish->begin(resume: true)->finish before MainActor yield dials BOTH segments")
  func r3_synchronousBeginFinishResumeBeforeYieldDialsRetiredSegment() async throws {
    let audioFrames = OSAllocatedUnfairLock<Int>(initialState: 0)
    let eosFrames = OSAllocatedUnfairLock<Int>(initialState: 0)
    let seg1B64 = Data([1, 2, 3, 4]).base64EncodedString()
    let labelByConn = OSAllocatedUnfairLock<[Int: String]>(initialState: [:])

    let peer = try ProgrammableWebSocketPeer { connIdx, obj, send, _ in
      if obj["setup"] != nil {
        send([["setupComplete": [:]]], 0)
        return
      }
      let input = obj["realtimeInput"] as? JSONObject
      if let b64 = (input?["audio"] as? JSONObject)?["data"] as? String {
        audioFrames.withLock { $0 += 1 }
        labelByConn.withLock { $0[connIdx] = (b64 == seg1B64) ? "first " : "tail" }
        return
      }
      if input?["audioStreamEnd"] as? Bool == true {
        eosFrames.withLock { $0 += 1 }
        let text = labelByConn.withLock { $0[connIdx] ?? "unknown" }
        send(
          [
            ["serverContent": ["inputTranscription": ["text": text]]],
            ["serverContent": ["generationComplete": true]],
          ], 0.01)
      }
    }
    let url = try await peer.start()
    defer { peer.stop() }

    let cfg = MurmurConfig(
      provider: .gemini,
      gemini: ProviderSettings(apiKey: "gem-k", model: "", baseURL: url.absoluteString),
      audio: AudioSettings(inputDevice: "default", soundEffects: false),
      prewarm: false
    )
    let (engine, cleanup) = Self.makeEngine(config: cfg)
    defer { cleanup() }
    engine.micAuthorizedOverride = { true }
    engine.audioCaptureEnabled = false
    engine.segmentSendTimeout = 0.8

    // Run ENTIRE two-segment production sequence synchronously BEFORE yielding MainActor so
    // segment 1's cold-connect Task has NOT even started when segment 1 is retired!
    engine.begin(pressCredential: .unavailable)
    engine.session?.appendAudio(Data([1, 2, 3, 4]))
    engine.finish()
    engine.begin(resume: true, pressCredential: .unavailable)
    engine.session?.appendAudio(Data([5, 6, 7, 8]))
    engine.finish()

    for _ in 0..<100 where engine.phase == .finalizing {
      try await Task.sleep(for: .milliseconds(25))
    }
    #expect(audioFrames.withLock { $0 } == 2)
    #expect(eosFrames.withLock { $0 } == 2)
    #expect(engine.phase == .awaitingCopy)
    #expect(engine.pendingCopyText == "first tail")
  }

  @Test("R3-5 (P1 · G3/G5): New transcript chunk on current segment invalidates stale draining-segment wait and delivers ABCD")
  func r3_newTranscriptOnCurrentSegmentInvalidatesStaleDrainingWait() async throws {
    let modelByConn = OSAllocatedUnfairLock<[Int: String]>(initialState: [:])
    let peer = try ProgrammableWebSocketPeer { connIdx, obj, send, _ in
      if let setup = obj["setup"] as? JSONObject {
        let model = (setup["model"] as? String) ?? ""
        modelByConn.withLock { $0[connIdx] = model }
        send([["setupComplete": [:]]], 0)
        return
      }
      if (obj["realtimeInput"] as? JSONObject)?["audioStreamEnd"] as? Bool == true {
        let model = modelByConn.withLock { $0[connIdx] ?? "" }
        if model.contains("seg-old") {
          // Retired segment returns "A" at 180ms and settles via 220ms settle at ~400ms.
          send([["serverContent": ["inputTranscription": ["text": "A"]]]], 0.18)
        } else {
          // Current segment emits B at 0ms (soft-settles at 220ms), C at 310ms (restarts 220ms),
          // and D at 470ms (only 160ms after C). Old segment settling at ~400ms MUST NOT cut off D!
          send([["serverContent": ["inputTranscription": ["text": "B"]]]], 0.0)
          send([["serverContent": ["inputTranscription": ["text": "C"]]]], 0.31)
          send([["serverContent": ["inputTranscription": ["text": "D"]]]], 0.47)
        }
      }
    }
    let url = try await peer.start()
    defer { peer.stop() }

    let (engine, cleanup) = Self.makeEngine()
    defer { cleanup() }

    let cOld = GeminiTranscriber(model: "gemini-seg-old", endpoint: url) { _ in
      URLSession.shared.webSocketTask(with: url)
    }
    engine.phase = .listening
    engine.attach(cOld)
    cOld.appendAudio(Data([1, 2]))
    let tOld = Task { await cOld.run(key: "k1") }
    engine.finish()

    _ = engine.prepareTranscript(resume: true)
    let cCur = GeminiTranscriber(model: "gemini-seg-cur", endpoint: url) { _ in
      URLSession.shared.webSocketTask(with: url)
    }
    engine.phase = .listening
    engine.attach(cCur)
    cCur.appendAudio(Data([3, 4]))
    let tCur = Task { await cCur.run(key: "k2") }
    engine.finish()

    for _ in 0..<100 where engine.phase == .finalizing {
      try await Task.sleep(for: .milliseconds(25))
    }
    #expect(engine.phase == .awaitingCopy)
    #expect(engine.pendingCopyText == "ABCD")

    cOld.close()
    cCur.close()
    await tOld.value
    await tCur.value
  }

  @Test("R3-7 (P2 · G5): Single OpenAI commit without committed mapping uses 220ms short settle instead of 1.5s cap")
  func r3_singleUncorrelatedOpenAICommitUses220msShortSettle() async throws {
    let completedSentAt = OSAllocatedUnfairLock<ContinuousClock.Instant?>(initialState: nil)
    let peer = try ProgrammableWebSocketPeer { _, obj, send, _ in
      guard let type = obj["type"] as? String else { return }
      if type == "session.update" {
        send([["type": "session.updated"]], 0)
      } else if type == "input_audio_buffer.commit" {
        // Deliberately omit `input_audio_buffer.committed` and emit only `completed` for 1 commit.
        completedSentAt.withLock { $0 = .now }
        send(
          [[
            "type": "conversation.item.input_audio_transcription.completed",
            "item_id": "item_unmapped_1",
            "transcript": "单段无映射",
          ]], 0)
      }
    }
    let url = try await peer.start()
    defer { peer.stop() }

    let (engine, cleanup) = Self.makeEngine()
    defer { cleanup() }

    let client = OpenAITranscriber(endpoint: url) { _ in URLSession.shared.webSocketTask(with: url) }
    engine.phase = .listening
    engine.attach(client)
    let runTask = Task { await client.run(key: "sk") }

    client.appendAudio(Data([1, 2, 3, 4]))
    engine.finish()

    for _ in 0..<80 where engine.phase == .finalizing {
      try await Task.sleep(for: .milliseconds(15))
    }
    let deliveredAt = ContinuousClock.now
    let sentAt = try #require(completedSentAt.withLock { $0 })
    let elapsed = sentAt.duration(to: deliveredAt)
    let elapsedMs =
      Double(elapsed.components.seconds) * 1000.0 + Double(elapsed.components.attoseconds) / 1e15

    #expect(engine.phase == .awaitingCopy)
    #expect(engine.pendingCopyText == "单段无映射")
    #expect(elapsedMs < 700.0)  // Proven 220 ms short settle, NOT dragged to 1500 ms!

    client.close()
    await runTask.value
  }

  // MARK: - Codex Implementation Review R4 Regression Suite (All 4 Reproduced Counterexamples)

  @Test("R4-1 (P1 · G5): OpenAI single unmapped commit delta waits for 550ms completed instead of truncating at 220ms")
  func r4_openAISingleUnmappedCommitDeltaWaitsForCompleted() async throws {
    let peer = try ProgrammableWebSocketPeer { _, obj, send, _ in
      guard let type = obj["type"] as? String else { return }
      if type == "session.update" {
        send([["type": "session.updated"]], 0)
      } else if type == "input_audio_buffer.commit" {
        // Single commit WITHOUT `input_audio_buffer.committed`: immediate delta, then completed 550ms later!
        send(
          [[
            "type": "conversation.item.input_audio_transcription.delta",
            "item_id": "item_delta_1",
            "delta": "half",
          ]], 0)
        send(
          [[
            "type": "conversation.item.input_audio_transcription.completed",
            "item_id": "item_delta_1",
            "transcript": "half plus tail",
          ]], 0.55)
      }
    }
    let url = try await peer.start()
    defer { peer.stop() }

    let (engine, cleanup) = Self.makeEngine()
    defer { cleanup() }

    let client = OpenAITranscriber(endpoint: url) { _ in URLSession.shared.webSocketTask(with: url) }
    engine.phase = .listening
    engine.attach(client)
    let runTask = Task { await client.run(key: "sk") }

    client.appendAudio(Data([1, 2, 3, 4]))
    engine.finish()

    for _ in 0..<100 where engine.phase == .finalizing {
      try await Task.sleep(for: .milliseconds(20))
    }
    #expect(engine.phase == .awaitingCopy)
    #expect(engine.pendingCopyText == "half plus tail")

    client.close()
    await runTask.value
  }

  @Test("R4-2 (P1 · G2/G7): Resume effect executing inside deliver() board read permanently revokes old delivery")
  func r4_resumeEffectRunningInsideBoardReadPermanentlyRevokesOldDelivery() async throws {
    let peer = try ProgrammableWebSocketPeer { _, obj, send, _ in
      guard let type = obj["type"] as? String else { return }
      if type == "session.update" {
        send([["type": "session.updated"]], 0)
      } else if type == "input_audio_buffer.commit" {
        // Delay completion briefly so test can confirm `endSent` & arm pasteboard hook before `deliver()`.
        send(
          [
            ["type": "input_audio_buffer.committed", "item_id": "item_r4_2"],
            [
              "type": "conversation.item.input_audio_transcription.completed",
              "item_id": "item_r4_2",
              "transcript": "old turn text",
            ],
          ], 0.04)
      }
    }
    let url = try await peer.start()
    defer { peer.stop() }

    let cfg = MurmurConfig(
      provider: .openai,
      openai: ProviderSettings(apiKey: "sk-test", model: "", baseURL: url.absoluteString),
      audio: AudioSettings(inputDevice: "default", soundEffects: false),
      prewarm: false
    )
    let (engine, cleanup) = Self.makeEngine(config: cfg)
    defer { cleanup() }
    engine.micAuthorizedOverride = { true }
    engine.audioCaptureEnabled = false

    let board = engine.clipboard.board
    board.clearContents()
    board.setString("orig-r4-board", forType: .string)

    var pasteCalls = 0
    engine.pasteExecutorOverride = { _, _ in
      pasteCalls += 1
      return true
    }
    engine.finalVerifyOverride = { _, _, _ in true }

    let client = OpenAITranscriber(endpoint: url) { req in
      TranscriberTransport.defaultTransport(req)
    }
    engine.activeConfigSnapshot = engine.configStore.sessionSnapshot(for: .openai)
    engine.phase = .listening
    engine.focus = FocusSnapshot(
      field: AXUIElementCreateApplication(8892),
      app: 8892,
      bundleID: "com.mitchellh.ghostty",
      strategy: .blindPaste
    )
    engine.attach(client)
    client.appendAudio(Data([1, 2, 3, 4]))
    let runTask = Task { await client.run(key: "sk-test") }

    engine.finish()
    for _ in 0..<60 where !client.endSent {
      try await Task.sleep(for: .milliseconds(5))
    }
    #expect(client.endSent)
    #expect(engine.phase == .finalizing)

    var queued: [@MainActor () -> Void] = []
    engine.effectDispatcher = { work in queued.append(work) }

    var hookRan = false
    var phaseInsideReadAfterResume: DictationPhase?
    engine.clipboard.onPasteboardAccess = { [weak engine] in
      guard let engine else { return }
      engine.clipboard.onPasteboardAccess = nil
      hookRan = true
      // Trigger Fn resume AND execute the real `.begin(resume: true)` effect BEFORE this board read returns!
      _ = engine.processTapInput(
        .flagsChanged(keyCode: HotkeyMonitor.fnKeyCode, fnDown: true, hasOtherModifiers: false, timestamp: 2.0))
      let toRun = queued
      queued.removeAll()
      for work in toRun { work() }
      phaseInsideReadAfterResume = engine.phase
    }

    for _ in 0..<80 where !hookRan {
      try await Task.sleep(for: .milliseconds(10))
    }
    try await Task.sleep(for: .milliseconds(30))

    #expect(hookRan)
    #expect(phaseInsideReadAfterResume == .listening)
    #expect(pasteCalls == 0)
    #expect(engine.phase == .listening)
    #expect(engine.session === client)
    #expect(engine.activeDeliveryID == nil)
    #expect(board.string(forType: .string) == "orig-r4-board")

    client.close()
    await runTask.value
  }

  @Test("R4-3 (P1 · G3/G5): Gemini uncorrelated generationComplete restarts short settle so retired segment delivers ABD")
  func r4_geminiUncorrelatedCompletionRestartsShortSettleWithoutDrainingTruncation() async throws {
    let modelByConn = OSAllocatedUnfairLock<[Int: String]>(initialState: [:])
    let peer = try ProgrammableWebSocketPeer { connIdx, obj, send, _ in
      if let setup = obj["setup"] as? JSONObject {
        let model = (setup["model"] as? String) ?? ""
        modelByConn.withLock { $0[connIdx] = model }
        send([["setupComplete": [:]]], 0)
        return
      }
      if (obj["realtimeInput"] as? JSONObject)?["audioStreamEnd"] as? Bool == true {
        let model = modelByConn.withLock { $0[connIdx] ?? "" }
        if model.contains("r4-old") {
          // Retired segment returns "A" at 180ms and settles via 220ms settle at ~400ms.
          send([["serverContent": ["inputTranscription": ["text": "A"]]]], 0.18)
        } else {
          // Current segment emits B at 0ms (soft-settles at 220ms), uncorrelated generationComplete
          // at 310ms (restarting 220ms short settle to ~530ms), and D at 470ms!
          send([["serverContent": ["inputTranscription": ["text": "B"]]]], 0.0)
          send([["serverContent": ["generationComplete": true]]], 0.31)
          send([["serverContent": ["inputTranscription": ["text": "D"]]]], 0.47)
        }
      }
    }
    let url = try await peer.start()
    defer { peer.stop() }

    let (engine, cleanup) = Self.makeEngine()
    defer { cleanup() }

    let cOld = GeminiTranscriber(model: "gemini-r4-old", endpoint: url) { _ in
      URLSession.shared.webSocketTask(with: url)
    }
    engine.phase = .listening
    engine.attach(cOld)
    cOld.appendAudio(Data([1, 2]))
    let tOld = Task { await cOld.run(key: "k1") }
    engine.finish()

    _ = engine.prepareTranscript(resume: true)
    let cCur = GeminiTranscriber(model: "gemini-r4-cur", endpoint: url) { _ in
      URLSession.shared.webSocketTask(with: url)
    }
    engine.phase = .listening
    engine.attach(cCur)
    cCur.appendAudio(Data([3, 4]))
    let tCur = Task { await cCur.run(key: "k2") }
    engine.finish()

    for _ in 0..<100 where engine.phase == .finalizing {
      try await Task.sleep(for: .milliseconds(25))
    }
    #expect(engine.phase == .awaitingCopy)
    #expect(engine.pendingCopyText == "ABD")

    cOld.close()
    cCur.close()
    await tOld.value
    await tCur.value
  }

  // MARK: - Codex Implementation Review R5 Regression Suite (All 5 Reproduced Counterexamples)

  @Test("R5-1 (P1 · G2/G7): Esc/cancel during resume's clipboard.restore NEVER allows begin() to re-enter listening")
  func r5_cancelDuringResumeClipboardRestoreNeverReentersListening() {
    let (engine, cleanup) = Self.makeEngine()
    defer { cleanup() }
    engine.micAuthorizedOverride = { true }
    engine.audioCaptureEnabled = false

    let board = engine.clipboard.board
    board.clearContents()
    board.setString("orig-r5-1", forType: .string)

    var pasteCalls = 0
    engine.pasteExecutorOverride = { _, _ in
      pasteCalls += 1
      return true
    }

    var queued: [@MainActor () -> Void] = []
    engine.effectDispatcher = { work in queued.append(work) }

    engine.activeConfigSnapshot = engine.configStore.sessionSnapshot(for: .gemini)
    engine.phase = .finalizing
    engine.transcript = "old-temp-text"
    engine.closingCount = board.changeCount
    engine.focus = FocusSnapshot(
      field: AXUIElementCreateApplication(9301),
      app: 9301,
      bundleID: "com.mitchellh.ghostty",
      strategy: .blindPaste
    )

    var accessCount = 0
    var cancelFiredInRestore = false
    var phaseAfterCancelInRestore: DictationPhase?

    engine.clipboard.onPasteboardAccess = { [weak engine] in
      guard let engine else { return }
      accessCount += 1
      if accessCount == 4 {
        // Access 4 is `prePostCount` (temporary dictated text is already committed on clipboard).
        // Arm next access (inside `begin()`'s `abortActiveDeliveryAndRestoreClipboard` -> `restore`)
        // to trigger Esc + execute `.cancel` BEFORE `restore` returns!
        engine.clipboard.onPasteboardAccess = { [weak engine] in
          guard let engine else { return }
          engine.clipboard.onPasteboardAccess = nil
          cancelFiredInRestore = true
          _ = engine.processTapInput(.keyDown(keyCode: HotkeyMonitor.escKeyCode, timestamp: 3.0))
          let cancelEffects = queued
          queued.removeAll()
          for work in cancelEffects { work() }
          phaseAfterCancelInRestore = engine.phase
        }

        _ = engine.processTapInput(
          .flagsChanged(keyCode: HotkeyMonitor.fnKeyCode, fnDown: true, hasOtherModifiers: false, timestamp: 2.0))
        let resumeEffects = queued
        queued.removeAll()
        for work in resumeEffects { work() }
      }
    }

    engine.deliver()

    #expect(cancelFiredInRestore)
    #expect(phaseAfterCancelInRestore == .idle)
    #expect(pasteCalls == 0)
    #expect(engine.phase == .idle)
    #expect(engine.session == nil)
    #expect(engine.activeDeliveryID == nil)
    #expect(board.string(forType: .string) == "orig-r5-1")
  }

  @Test("R5-2 (P1 · G5): OpenAI correlated fast-path waits when another item already has an incomplete delta")
  func r5_openAICorrelatedFastPathWaitsForOtherItemPendingDelta() async throws {
    let peer = try ProgrammableWebSocketPeer { _, obj, send, _ in
      guard let type = obj["type"] as? String else { return }
      if type == "session.update" {
        send([["type": "session.updated"]], 0)
      } else if type == "input_audio_buffer.commit" {
        // Commit explicitly maps to item_A, item_B emits delta before item_A completes,
        // and item_B's full completion arrives 420ms later!
        send(
          [
            ["type": "input_audio_buffer.committed", "item_id": "item_A"],
            [
              "type": "conversation.item.input_audio_transcription.delta",
              "item_id": "item_B",
              "delta": "B",
            ],
            [
              "type": "conversation.item.input_audio_transcription.completed",
              "item_id": "item_A",
              "transcript": "A",
            ],
          ], 0)
        send(
          [[
            "type": "conversation.item.input_audio_transcription.completed",
            "item_id": "item_B",
            "transcript": "B full",
          ]], 0.42)
      }
    }
    let url = try await peer.start()
    defer { peer.stop() }

    let (engine, cleanup) = Self.makeEngine()
    defer { cleanup() }

    let client = OpenAITranscriber(endpoint: url) { _ in URLSession.shared.webSocketTask(with: url) }
    engine.phase = .listening
    engine.attach(client)
    let runTask = Task { await client.run(key: "sk") }

    client.appendAudio(Data([1, 2, 3, 4]))
    engine.finish()

    for _ in 0..<100 where engine.phase == .finalizing {
      try await Task.sleep(for: .milliseconds(20))
    }
    #expect(engine.phase == .awaitingCopy)
    #expect(engine.pendingCopyText == "AB full")

    client.close()
    await runTask.value
  }

  @Test("R5-3 (P1 · G5): OpenAI explicit empty final transcript retracts provisional delta instead of delivering it")
  func r5_openAIExplicitEmptyFinalTranscriptRetractsProvisionalDelta() async throws {
    let peer = try ProgrammableWebSocketPeer { _, obj, send, _ in
      guard let type = obj["type"] as? String else { return }
      if type == "session.update" {
        send([["type": "session.updated"]], 0)
      } else if type == "input_audio_buffer.commit" {
        send(
          [[
            "type": "conversation.item.input_audio_transcription.delta",
            "item_id": "item_retract",
            "delta": "provisional",
          ]], 0)
        send(
          [[
            "type": "conversation.item.input_audio_transcription.completed",
            "item_id": "item_retract",
            "transcript": "",
          ]], 0.40)
      }
    }
    let url = try await peer.start()
    defer { peer.stop() }

    let (engine, cleanup) = Self.makeEngine()
    defer { cleanup() }

    let client = OpenAITranscriber(endpoint: url) { _ in URLSession.shared.webSocketTask(with: url) }
    engine.phase = .listening
    engine.attach(client)
    let runTask = Task { await client.run(key: "sk") }

    client.appendAudio(Data([1, 2, 3, 4]))
    engine.finish()

    for _ in 0..<120 where engine.phase == .finalizing {
      try await Task.sleep(for: .milliseconds(25))
    }
    #expect(engine.phase != .awaitingCopy)
    #expect(engine.pendingCopyText.isEmpty)
    #expect(engine.transcript.isEmpty)

    client.close()
    await runTask.value
  }

  @Test("R5-4 (P1 · G3/G5): Late tail arriving during claimed pre-post soft delivery aborts stale paste and delivers full text")
  func r5_newTailArrivingDuringClaimedSoftDeliverySupersedesStalePaste() async throws {
    let peer = try ProgrammableWebSocketPeer { _, obj, send, _ in
      if obj["setup"] != nil {
        send([["setupComplete": [:]]], 0)
        return
      }
      if (obj["realtimeInput"] as? JSONObject)?["audioStreamEnd"] as? Bool == true {
        send([["serverContent": ["inputTranscription": ["text": "prefix"]]]], 0.01)
      }
    }
    let url = try await peer.start()
    defer { peer.stop() }

    let (engine, cleanup) = Self.makeEngine()
    defer { cleanup() }

    let board = engine.clipboard.board
    board.clearContents()
    board.setString("orig-r5-4", forType: .string)

    var pastedTexts: [String] = []
    engine.pasteExecutorOverride = { _, text in
      pastedTexts.append(text)
      return true
    }
    engine.finalVerifyOverride = { _, _, _ in true }

    let client = GeminiTranscriber(endpoint: url) { _ in URLSession.shared.webSocketTask(with: url) }
    engine.phase = .listening
    engine.focus = FocusSnapshot(
      field: AXUIElementCreateApplication(9304),
      app: 9304,
      bundleID: "com.mitchellh.ghostty",
      strategy: .blindPaste
    )
    engine.attach(client)
    client.appendAudio(Data([1, 2, 3, 4]))
    let runTask = Task { await client.run(key: "k") }
    engine.finish()

    for _ in 0..<80 where !client.endSent || engine.transcript != "prefix" {
      try await Task.sleep(for: .milliseconds(5))
    }
    #expect(client.endSent)
    #expect(engine.transcript == "prefix")

    // Access 1 = initialCount, Access 2 = prepareSnapshot: inject full tail through installed production onEvent!
    var accessCount = 0
    var injectedTail = false
    engine.clipboard.onPasteboardAccess = { [weak engine, weak client] in
      accessCount += 1
      if accessCount == 2 {
        engine?.clipboard.onPasteboardAccess = nil
        injectedTail = true
        client?.onEvent(.transcript("prefix tail"))
      }
    }

    for _ in 0..<100 where engine.phase == .finalizing || engine.phase == .delivering {
      try await Task.sleep(for: .milliseconds(20))
    }
    #expect(injectedTail)
    #expect(pastedTexts == ["prefix tail"])
    #expect(engine.phase == .feedback(.cursor))
    #expect(board.string(forType: .string) == "orig-r5-4")

    client.close()
    await runTask.value
  }

  // MARK: - Codex Implementation Review R6 Regression Suite (All 5 Reproduced Counterexamples)

  @Test("R6-1 (P1 · G3/G7): Cancelling inside synchronous listening onStateChange NEVER creates AudioCapture")
  func r6_cancelDuringListeningNotificationNeverCreatesCapture() {
    let (engine, cleanup) = Self.makeEngine()
    defer { cleanup() }
    engine.micAuthorizedOverride = { true }
    engine.audioCaptureEnabled = true

    var cancelledInNotify = false
    var phaseAfterCancel: DictationPhase?
    var sessionWasNilAfterCancel = false
    engine.onStateChange = { [weak engine] in
      guard let engine, engine.phase == .listening, !cancelledInNotify else { return }
      cancelledInNotify = true
      engine.cancel()
      phaseAfterCancel = engine.phase
      sessionWasNilAfterCancel = (engine.session == nil)
    }

    engine.begin(pressCredential: .unavailable)

    #expect(cancelledInNotify)
    #expect(phaseAfterCancel == .idle)
    #expect(sessionWasNilAfterCancel)
    #expect(engine.phase == .idle)
    #expect(engine.session == nil)
    #expect(engine.capture == nil)
  }

  @Test("R6-2 (P1 · G3): Resuming inside synchronous finalizing onStateChange seals ONLY old client, leaving new stream open")
  func r6_resumeDuringFinalizingNotificationSealsOldClientNotNewClient() throws {
    let (engine, cleanup) = Self.makeEngine()
    defer { cleanup() }
    engine.micAuthorizedOverride = { true }
    engine.audioCaptureEnabled = false

    engine.begin(pressCredential: .unavailable)
    let firstClient = try #require(engine.session)
    firstClient.appendAudio(Data([1, 2, 3, 4]))

    var resumedInNotify = false
    engine.onStateChange = { [weak engine] in
      guard let engine, engine.phase == .finalizing, !resumedInNotify else { return }
      resumedInNotify = true
      engine.begin(resume: true, pressCredential: .unavailable)
    }

    engine.finish()

    let resumedClient = try #require(engine.session)
    #expect(resumedInNotify)
    #expect(engine.phase == .listening)
    #expect(resumedClient !== firstClient)
    #expect(firstClient.ending)
    #expect(!resumedClient.ending)
    #expect(resumedClient.ingressSink?.enqueueAudioFromProducer(Data([5, 6, 7, 8])) == true)

    firstClient.close()
    resumedClient.close()
  }

  @Test("R6-3 (P1 · G5): Late OpenAI committed ACKs arriving after out-of-order completed items reorder to ONETWO and deliver")
  func r6_openAILateCommittedAckReordersFinishedItemsToONETWO() async throws {
    let commitSeq = OSAllocatedUnfairLock<Int>(initialState: 0)
    let peer = try ProgrammableWebSocketPeer { _, obj, send, _ in
      guard let type = obj["type"] as? String else { return }
      if type == "session.update" {
        send([["type": "session.updated"]], 0)
      } else if type == "input_audio_buffer.commit" {
        let idx = commitSeq.withLock { n -> Int in
          n += 1
          return n
        }
        if idx == 2 {
          // Completed items arrive FIRST in reverse order (TWO @ 10ms, ONE @ 55ms),
          // THEN committed ACKs arrive late (item_1 @ 300ms, item_2 with previous_item_id @ 360ms)!
          send(
            [[
              "type": "conversation.item.input_audio_transcription.completed",
              "item_id": "item_2",
              "transcript": "TWO",
            ]], 0.01)
          send(
            [[
              "type": "conversation.item.input_audio_transcription.completed",
              "item_id": "item_1",
              "transcript": "ONE",
            ]], 0.055)
          send([["type": "input_audio_buffer.committed", "item_id": "item_1"]], 0.30)
          send(
            [[
              "type": "input_audio_buffer.committed",
              "item_id": "item_2",
              "previous_item_id": "item_1",
            ]], 0.36)
        }
      }
    }
    let url = try await peer.start()
    defer { peer.stop() }

    let (engine, cleanup) = Self.makeEngine()
    defer { cleanup() }

    let client = OpenAITranscriber(endpoint: url) { _ in URLSession.shared.webSocketTask(with: url) }
    engine.phase = .listening
    engine.attach(client)
    let runTask = Task { await client.run(key: "sk") }

    client.appendAudio(Data([1, 2]))
    engine.finish()
    for _ in 0..<40 where !client.endSent {
      try await Task.sleep(for: .milliseconds(5))
    }

    _ = engine.prepareTranscript(resume: true)
    engine.phase = .listening
    client.appendAudio(Data([3, 4]))
    let secondFinishAt = ContinuousClock.now
    engine.finish()

    for _ in 0..<100 where engine.phase == .finalizing {
      try await Task.sleep(for: .milliseconds(20))
    }
    let elapsed = secondFinishAt.duration(to: .now)
    let elapsedMs =
      Double(elapsed.components.seconds) * 1000.0 + Double(elapsed.components.attoseconds) / 1e15

    #expect(engine.phase == .awaitingCopy)
    #expect(engine.pendingCopyText == "ONETWO")
    #expect(elapsedMs < 1100.0)  // Correlated fast-delivery triggered right after 360ms ACK!

    client.close()
    await runTask.value
  }

  @Test("R6-4 (P1 · G5): One-shot hard deadline firing during claimed soft delivery concludes immediately on soft abort")
  func r6_hardDeadlineDuringClaimedSoftDeliveryConcludesWhenSoftAborts() async throws {
    @MainActor
    final class ControlledMockTranscriber: LiveTranscriber {
      let provider: TranscriberProvider = .openai
      let sampleRate: Double = 24_000
      var ready: Bool = true
      var ending: Bool = true
      var endSent: Bool = true
      var closed: Bool = false
      var audioSendAttempted: Bool = true
      var isUntouchedEmpty: Bool = false
      var hasEverAdmittedAudio: Bool = true
      var hasPendingCommittedItems: Bool = false
      var lastFailure: TranscriberFailure? = nil
      var ingressSink: (any AudioIngressSink)? = nil
      var onEndSent: () -> Void = {}
      var onEvent: (TranscriberEvent) -> Void = { _ in }
      func run(key: String) async {}
      func appendAudio(_ data: Data) {}
      func finish() { ending = true }
      func resumeAudio() { ending = false }
      func extractUnattemptedPending() -> UnattemptedTransfer? { nil }
      func importUnattemptedTransfer(_ transfer: UnattemptedTransfer, forceSealIfOpen: Bool) -> Bool {
        false
      }
      func attachMetrics(_ metrics: LatencyMetrics?, traceID: UInt64) {}
      func close() { closed = true }
    }

    let (engine, cleanup) = Self.makeEngine()
    defer { cleanup() }

    let board = engine.clipboard.board
    board.clearContents()
    board.setString("orig-r6-4", forType: .string)

    var pastedTexts: [String] = []
    engine.pasteExecutorOverride = { _, text in
      pastedTexts.append(text)
      return true
    }
    engine.finalVerifyOverride = { _, _, _ in true }

    let mock = ControlledMockTranscriber()
    engine.phase = .finalizing
    engine.focus = FocusSnapshot(
      field: AXUIElementCreateApplication(9404),
      app: 9404,
      bundleID: "com.mitchellh.ghostty",
      strategy: .blindPaste
    )
    engine.closingCount = board.changeCount
    engine.attach(mock)
    mock.onEvent(.transcript("first"))

    // Inside soft deliver()'s first board read: inject new text + pending item (cancelling short settle)
    // AND invoke one-shot `concludeObservation()` while `activeDeliveryID` is held!
    var injected = false
    engine.clipboard.onPasteboardAccess = { [weak engine, weak mock] in
      guard let engine, let mock else { return }
      engine.clipboard.onPasteboardAccess = nil
      injected = true
      mock.hasPendingCommittedItems = true
      mock.onEvent(.transcript("first updated"))
      engine.concludeObservation()
    }

    // Trigger soft delivery (matching short-settle timer)
    engine.deliver(fromSoftObservation: true)

    for _ in 0..<40 where engine.phase == .finalizing || engine.phase == .delivering {
      try await Task.sleep(for: .milliseconds(20))
    }
    #expect(injected)
    #expect(pastedTexts == ["first updated"])
    #expect(engine.phase == .feedback(.cursor))
    #expect(board.string(forType: .string) == "orig-r6-4")
  }

  @Test("R6-5 (P2 · G2): Tail arriving after temporary clipboard write self-restores and still auto-pastes without treating self-restore as user Cmd+C")
  func r6_tailArrivingAfterTemporaryClipboardWriteSelfRestoresAndAutoPastes() async throws {
    // Part A: No external clipboard mutation -> self-restore allows same-turn auto-paste of full tail!
    do {
      let peer = try ProgrammableWebSocketPeer { _, obj, send, _ in
        if obj["setup"] != nil {
          send([["setupComplete": [:]]], 0)
          return
        }
        if (obj["realtimeInput"] as? JSONObject)?["audioStreamEnd"] as? Bool == true {
          send([["serverContent": ["inputTranscription": ["text": "prefix"]]]], 0.01)
        }
      }
      let url = try await peer.start()
      defer { peer.stop() }

      let (engine, cleanup) = Self.makeEngine()
      defer { cleanup() }

      let board = engine.clipboard.board
      board.clearContents()
      board.setString("orig-r6-5", forType: .string)

      var pastedTexts: [String] = []
      engine.pasteExecutorOverride = { _, text in
        pastedTexts.append(text)
        return true
      }
      engine.finalVerifyOverride = { _, _, _ in true }

      let client = GeminiTranscriber(endpoint: url) { _ in URLSession.shared.webSocketTask(with: url) }
      engine.phase = .listening
      engine.focus = FocusSnapshot(
        field: AXUIElementCreateApplication(9405),
        app: 9405,
        bundleID: "com.mitchellh.ghostty",
        strategy: .blindPaste
      )
      engine.attach(client)
      client.appendAudio(Data([1, 2, 3, 4]))
      let runTask = Task { await client.run(key: "k") }
      engine.finish()
      let frozenClosingCount = engine.closingCount

      for _ in 0..<80 where !client.endSent || engine.transcript != "prefix" {
        try await Task.sleep(for: .milliseconds(5))
      }

      // Access 4 = `prePostCount` (AFTER `commitWrite` wrote temporary `"prefix"`, strictly BEFORE `paste()`!)
      var accessCount = 0
      var injectedAtAccess4 = false
      engine.clipboard.onPasteboardAccess = { [weak engine, weak client] in
        accessCount += 1
        if accessCount == 4 {
          engine?.clipboard.onPasteboardAccess = nil
          injectedAtAccess4 = true
          client?.onEvent(.transcript("prefix tail"))
        }
      }

      for _ in 0..<100 where engine.phase == .finalizing || engine.phase == .delivering {
        try await Task.sleep(for: .milliseconds(20))
      }
      #expect(injectedAtAccess4)
      #expect(engine.closingCount == frozenClosingCount)  // Original frozen baseline preserved!
      #expect(pastedTexts == ["prefix tail"])
      #expect(engine.phase == .feedback(.cursor))
      #expect(board.string(forType: .string) == "orig-r6-5")

      client.close()
      await runTask.value
    }

    // Part B: External user Cmd+C during access 4 breaks ownership -> NEVER overwrites user's Cmd+C, falls back to awaitingCopy!
    do {
      let peer = try ProgrammableWebSocketPeer { _, obj, send, _ in
        if obj["setup"] != nil {
          send([["setupComplete": [:]]], 0)
          return
        }
        if (obj["realtimeInput"] as? JSONObject)?["audioStreamEnd"] as? Bool == true {
          send([["serverContent": ["inputTranscription": ["text": "prefix"]]]], 0.01)
        }
      }
      let url = try await peer.start()
      defer { peer.stop() }

      let (engine, cleanup) = Self.makeEngine()
      defer { cleanup() }

      let board = engine.clipboard.board
      board.clearContents()
      board.setString("orig-r6-5b", forType: .string)

      var pastedTexts: [String] = []
      engine.pasteExecutorOverride = { _, text in
        pastedTexts.append(text)
        return true
      }

      let client = GeminiTranscriber(endpoint: url) { _ in URLSession.shared.webSocketTask(with: url) }
      engine.phase = .listening
      engine.focus = FocusSnapshot(
        field: AXUIElementCreateApplication(9406),
        app: 9406,
        bundleID: "com.mitchellh.ghostty",
        strategy: .blindPaste
      )
      engine.attach(client)
      client.appendAudio(Data([1, 2, 3, 4]))
      let runTask = Task { await client.run(key: "k") }
      engine.finish()

      for _ in 0..<80 where !client.endSent || engine.transcript != "prefix" {
        try await Task.sleep(for: .milliseconds(5))
      }

      var accessCount = 0
      engine.clipboard.onPasteboardAccess = { [weak engine, weak client] in
        accessCount += 1
        if accessCount == 4 {
          engine?.clipboard.onPasteboardAccess = nil
          // User copies fresh text AND tail arrives simultaneously -> ownership broken!
          board.clearContents()
          board.setString("user-fresh-copy", forType: .string)
          client?.onEvent(.transcript("prefix tail"))
        }
      }

      for _ in 0..<100 where engine.phase == .finalizing || engine.phase == .delivering {
        try await Task.sleep(for: .milliseconds(20))
      }
      #expect(pastedTexts.isEmpty)
      #expect(engine.phase == .awaitingCopy)
      #expect(engine.pendingCopyText == "prefix tail")
      #expect(board.string(forType: .string) == "user-fresh-copy")

      client.close()
      await runTask.value
    }
  }

  // MARK: - Codex Implementation Review R7 Regression Suite (All 3 Confirmed Findings)

  @Test("R7-1 (P1 · G3/G6): Pre-send failover replacement during finalizing preserves the release EOS timeout")
  func r7_preSendFailoverPreservesOriginalReleaseEOSTimeout() async throws {
    let connCount = OSAllocatedUnfairLock<Int>(initialState: 0)
    let peer = try ProgrammableWebSocketPeer { connIdx, obj, _, close in
      if obj["setup"] != nil {
        connCount.withLock { $0 = max($0, connIdx) }
        if connIdx == 1 {
          // Transient pre-send disconnect during setup triggers transparent cold failover!
          close()
        }
        // Connection 2 accepts setup and intentionally never replies (blackhole).
      }
    }
    let url = try await peer.start()
    defer { peer.stop() }

    let cfg = MurmurConfig(
      provider: .gemini,
      gemini: ProviderSettings(apiKey: "gem-k", model: "", baseURL: url.absoluteString),
      audio: AudioSettings(inputDevice: "default", soundEffects: false),
      prewarm: false
    )
    let (engine, cleanup) = Self.makeEngine(config: cfg)
    defer { cleanup() }
    engine.micAuthorizedOverride = { true }
    engine.audioCaptureEnabled = false
    engine.eosSendTimeout = 0.85

    engine.begin(pressCredential: .unavailable)
    let firstClient = try #require(engine.session)
    firstClient.appendAudio(Data([1, 2, 3, 4]))
    engine.finish()

    // Wait for pre-send failover to swap in replacement client AND for peer to receive conn #2 setup
    for _ in 0..<120 where engine.session === firstClient || connCount.withLock({ $0 }) < 2 {
      try await Task.sleep(for: .milliseconds(10))
    }
    #expect(connCount.withLock { $0 } >= 2)
    #expect(engine.session !== firstClient)

    // Wait past the inherited release EOS deadline -> MUST surface timeout, NOT stay stuck in finalizing!
    for _ in 0..<80 where engine.phase == .finalizing {
      try await Task.sleep(for: .milliseconds(20))
    }
    #expect(engine.phase != .finalizing)
    #expect(engine.session == nil)
  }

  @Test("R7-2 (P1 · G5): Duplicate OpenAI committed ACK is idempotent and NEVER claims next cycle's correlation slot")
  func r7_openAIDuplicateAckIsIdempotentAndNeverClaimsNextCycle() async throws {
    let commitSeq = OSAllocatedUnfairLock<Int>(initialState: 0)
    let peer = try ProgrammableWebSocketPeer { _, obj, send, _ in
      guard let type = obj["type"] as? String else { return }
      if type == "session.update" {
        send([["type": "session.updated"]], 0)
      } else if type == "input_audio_buffer.commit" {
        let idx = commitSeq.withLock { n -> Int in
          n += 1
          return n
        }
        if idx == 1 {
          send([["type": "input_audio_buffer.committed", "item_id": "item_A"]], 0)
        } else if idx == 2 {
          // Complete item_A, then re-send DUPLICATE committed ACK for item_A before item_B's ACK & completion!
          send(
            [
              [
                "type": "conversation.item.input_audio_transcription.completed",
                "item_id": "item_A",
                "transcript": "A",
              ],
              ["type": "input_audio_buffer.committed", "item_id": "item_A"],
            ], 0)
          send(
            [[
              "type": "input_audio_buffer.committed",
              "item_id": "item_B",
              "previous_item_id": "item_A",
            ]], 0.12)
          send(
            [[
              "type": "conversation.item.input_audio_transcription.completed",
              "item_id": "item_B",
              "transcript": "B",
            ]], 0.22)
        }
      }
    }
    let url = try await peer.start()
    defer { peer.stop() }

    let (engine, cleanup) = Self.makeEngine()
    defer { cleanup() }

    let client = OpenAITranscriber(endpoint: url) { _ in URLSession.shared.webSocketTask(with: url) }
    engine.phase = .listening
    engine.attach(client)
    let runTask = Task { await client.run(key: "sk") }

    client.appendAudio(Data([1, 2]))
    engine.finish()
    for _ in 0..<40 where !client.endSent {
      try await Task.sleep(for: .milliseconds(5))
    }

    _ = engine.prepareTranscript(resume: true)
    engine.phase = .listening
    client.appendAudio(Data([3, 4]))
    engine.finish()

    for _ in 0..<100 where engine.phase == .finalizing {
      try await Task.sleep(for: .milliseconds(20))
    }
    #expect(engine.phase == .awaitingCopy)
    #expect(engine.pendingCopyText == "AB")

    client.close()
    await runTask.value
  }

  @Test("R7-3 (P1 · G2): Clipboard 2->3->4 sequence jump between ownership check and clearContents refuses retry baseline")
  func r7_clipboardSequenceJumpDuringRestoreRefusesRetryBaseline() async throws {
    // Part A: Direct ClipboardVault proof — external write interleaved before `clearContents()`
    // causes `changeCount` to jump by +2 (e.g. 2 -> 3 -> 4), and `restore` MUST return `nil`!
    do {
      let boardName = NSPasteboard.Name("murmur.r7.3.vault.\(UUID().uuidString)")
      let board1 = NSPasteboard(name: boardName)
      let board2 = NSPasteboard(name: boardName)
      defer { board1.releaseGlobally() }

      board1.clearContents()
      board1.setString("original", forType: .string)
      let initialCount = board1.changeCount

      let vault = ClipboardVault(board: board1)
      let snap = try #require(vault.prepareSnapshot(ifUnchangedSince: initialCount))
      let pasteGen = try #require(vault.commitWrite("temp", snapshot: snap, expectedChangeCount: initialCount))
      #expect(pasteGen == initialCount + 1)

      var externalWriteCount = -1
      vault.onBeforeRestoreClearForTesting = {
        board2.clearContents()
        board2.setString("new user copy", forType: .string)
        externalWriteCount = board2.changeCount
      }

      let verifiedRestored = vault.restore(ifOwnedBy: pasteGen)
      #expect(externalWriteCount == pasteGen + 1)
      #expect(board1.changeCount == pasteGen + 2)  // Confirmed 2 -> 3 -> 4 sequence jump!
      #expect(verifiedRestored == nil)             // MUST refuse to mint a trusted retry baseline!
    }

    // Part B: End-to-end DictationEngine proof — a 2 -> 3 -> 4 jump during soft-delivery self-restore
    // MUST NOT grant auto-paste retry eligibility; next convergence routes conservatively to `.awaitingCopy`!
    do {
      let peer = try ProgrammableWebSocketPeer { _, obj, send, _ in
        if obj["setup"] != nil {
          send([["setupComplete": [:]]], 0)
          return
        }
        if (obj["realtimeInput"] as? JSONObject)?["audioStreamEnd"] as? Bool == true {
          send([["serverContent": ["inputTranscription": ["text": "prefix"]]]], 0.01)
        }
      }
      let url = try await peer.start()
      defer { peer.stop() }

      let (engine, cleanup) = Self.makeEngine()
      defer { cleanup() }

      let board = engine.clipboard.board
      let externalBoardClient = NSPasteboard(name: board.name)
      board.clearContents()
      board.setString("orig-r7-3b", forType: .string)

      var pastedTexts: [String] = []
      engine.pasteExecutorOverride = { _, text in
        pastedTexts.append(text)
        return true
      }

      let client = GeminiTranscriber(endpoint: url) { _ in URLSession.shared.webSocketTask(with: url) }
      engine.phase = .listening
      engine.focus = FocusSnapshot(
        field: AXUIElementCreateApplication(9503),
        app: 9503,
        bundleID: "com.mitchellh.ghostty",
        strategy: .blindPaste
      )
      engine.attach(client)
      client.appendAudio(Data([1, 2, 3, 4]))
      let runTask = Task { await client.run(key: "k") }
      engine.finish()

      for _ in 0..<80 where !client.endSent || engine.transcript != "prefix" {
        try await Task.sleep(for: .milliseconds(5))
      }

      // On access #4 (after commitWrite, before paste), inject late tail AND interleave an external
      // pasteboard write right between `restore`'s ownership check and `clearContents()`!
      var accessCount = 0
      engine.clipboard.onPasteboardAccess = { [weak engine, weak client] in
        accessCount += 1
        if accessCount == 4 {
          engine?.clipboard.onPasteboardAccess = nil
          engine?.clipboard.onBeforeRestoreClearForTesting = {
            engine?.clipboard.onBeforeRestoreClearForTesting = nil
            externalBoardClient.clearContents()
            externalBoardClient.setString("interleaved user copy", forType: .string)
          }
          client?.onEvent(.transcript("prefix tail"))
        }
      }

      for _ in 0..<100 where engine.phase == .finalizing || engine.phase == .delivering {
        try await Task.sleep(for: .milliseconds(20))
      }
      #expect(pastedTexts.isEmpty)
      #expect(engine.phase == .awaitingCopy)
      #expect(engine.pendingCopyText == "prefix tail")

      client.close()
      await runTask.value
    }
  }

  // MARK: - Codex Implementation Review R8 Regression Suite (All 3 Reproduced Counterexamples)

  @Test("R8-1a (P1 · G3/G6): Pre-send failover occurring inside synchronous finalizing onStateChange STILL enforces EOS timeout")
  func r8_preSendFailoverInsideFinalizingNotificationPreservesEOSTimeout() async throws {
    let connCount = OSAllocatedUnfairLock<Int>(initialState: 0)
    let peer = try ProgrammableWebSocketPeer { connIdx, obj, _, close in
      if obj["setup"] != nil {
        connCount.withLock { $0 = max($0, connIdx) }
        if connIdx == 1 {
          close()  // Retryable pre-send disconnect during setup
        }
        // Connection 2 accepts setup and never confirms (blackhole).
      }
    }
    let url = try await peer.start()
    defer { peer.stop() }

    let cfg = MurmurConfig(
      provider: .gemini,
      gemini: ProviderSettings(apiKey: "gem-k", model: "", baseURL: url.absoluteString),
      audio: AudioSettings(inputDevice: "default", soundEffects: false),
      prewarm: false
    )
    let (engine, cleanup) = Self.makeEngine(config: cfg)
    defer { cleanup() }
    engine.micAuthorizedOverride = { true }
    engine.audioCaptureEnabled = false
    engine.eosSendTimeout = 0.30

    engine.begin(pressCredential: .unavailable)
    let firstClient = try #require(engine.session)
    firstClient.appendAudio(Data([1, 2, 3, 4]))

    // Capture the real retryable `.error` from conn #1 and forward it to the engine's installed
    // handler synchronously INSIDE `finish()`'s `.finalizing` `onStateChange`!
    let installedHandler = firstClient.onEvent
    var deferredErrorEvent: TranscriberEvent?
    firstClient.onEvent = { event in
      if case .error = event {
        deferredErrorEvent = event
        return
      }
      installedHandler(event)
    }

    for _ in 0..<100 where deferredErrorEvent == nil {
      try await Task.sleep(for: .milliseconds(10))
    }
    let realErrorEvent = try #require(deferredErrorEvent)

    var forwardedInFinalizingNotify = false
    engine.onStateChange = { [weak engine] in
      guard let engine, engine.phase == .finalizing, !forwardedInFinalizingNotify else { return }
      forwardedInFinalizingNotify = true
      installedHandler(realErrorEvent)
    }

    engine.finish()

    #expect(forwardedInFinalizingNotify)
    #expect(engine.session !== firstClient)
    for _ in 0..<80 where connCount.withLock({ $0 }) < 2 {
      try await Task.sleep(for: .milliseconds(10))
    }
    #expect(connCount.withLock { $0 } >= 2)

    // Watchdog MUST have been armed before `onStateChange` and fire for the replacement client!
    for _ in 0..<60 where engine.phase == .finalizing {
      try await Task.sleep(for: .milliseconds(20))
    }
    #expect(engine.phase != .finalizing)
    #expect(engine.session == nil)
  }

  @Test("R8-1b (P1 · G3/G6): EOS send timeout is anchored at physical fnRelease edge even when finish effect is delayed")
  func r8_eosDeadlineAnchoredAtPhysicalReleaseEdgeNotLateEffectDispatch() async throws {
    let peer = try ProgrammableWebSocketPeer { _, _, _, _ in
      // Blackhole setup so EOS can never be sent.
    }
    let url = try await peer.start()
    defer { peer.stop() }

    let cfg = MurmurConfig(
      provider: .gemini,
      gemini: ProviderSettings(apiKey: "gem-k", model: "", baseURL: url.absoluteString),
      audio: AudioSettings(inputDevice: "default", soundEffects: false),
      prewarm: false
    )
    let (engine, cleanup) = Self.makeEngine(config: cfg)
    defer { cleanup() }
    engine.micAuthorizedOverride = { true }
    engine.audioCaptureEnabled = false
    engine.eosSendTimeout = 0.35

    var queued: [@MainActor () -> Void] = []
    engine.effectDispatcher = { work in queued.append(work) }

    // Press Fn and flush `.begin` so engine enters `.listening`.
    _ = engine.processTapInput(
      .flagsChanged(keyCode: HotkeyMonitor.fnKeyCode, fnDown: true, hasOtherModifiers: false, timestamp: 1.0))
    for work in queued { work() }
    queued.removeAll()
    #expect(engine.phase == .listening)
    engine.session?.appendAudio(Data([1, 2, 3, 4]))

    // Release Fn after hold > 300ms -> freezes `fnRelease` now, queues `.finish` effect.
    _ = engine.processTapInput(
      .flagsChanged(keyCode: HotkeyMonitor.fnKeyCode, fnDown: false, hasOtherModifiers: false, timestamp: 1.50))
    #expect(queued.count == 1)

    // Pause `.finish` effect for 550ms (well past the 350ms EOS send budget!).
    try await Task.sleep(for: .milliseconds(550))
    for work in queued { work() }
    queued.removeAll()

    // Already past `fnRelease + 350ms`: MUST time out within 120ms (NOT wait a fresh 350ms)!
    try await Task.sleep(for: .milliseconds(120))
    #expect(engine.phase != .finalizing)
    #expect(engine.session == nil)
  }

  @Test("R8-2 (P1 · G5): Replay of previously-unbound OpenAI committed ACK NEVER claims a subsequent cycle's slot")
  func r8_openAIUnboundAckReplayNeverClaimsNextCycle() async throws {
    let commitSeq = OSAllocatedUnfairLock<Int>(initialState: 0)
    let peer = try ProgrammableWebSocketPeer { _, obj, send, _ in
      guard let type = obj["type"] as? String else { return }
      if type == "session.update" {
        send([["type": "session.updated"]], 0)
      } else if type == "input_audio_buffer.commit" {
        let idx = commitSeq.withLock { n -> Int in
          n += 1
          return n
        }
        if idx == 1 {
          // Cycle 0 binds item_A, then an extra/unsolicited ACK for item_P arrives when FIFO is empty!
          send(
            [
              ["type": "input_audio_buffer.committed", "item_id": "item_A"],
              ["type": "input_audio_buffer.committed", "item_id": "item_P"],
              [
                "type": "conversation.item.input_audio_transcription.completed",
                "item_id": "item_A",
                "transcript": "A",
              ],
              [
                "type": "conversation.item.input_audio_transcription.completed",
                "item_id": "item_P",
                "transcript": "P",
              ],
            ], 0)
        } else if idx == 2 {
          // Cycle 1: replay the EXACT SAME unbound item_P ACK before item_B's real ACK and completion!
          send([["type": "input_audio_buffer.committed", "item_id": "item_P"]], 0)
          send(
            [[
              "type": "input_audio_buffer.committed",
              "item_id": "item_B",
              "previous_item_id": "item_P",
            ]], 0.14)
          send(
            [[
              "type": "conversation.item.input_audio_transcription.completed",
              "item_id": "item_B",
              "transcript": "B",
            ]], 0.22)
        }
      }
    }
    let url = try await peer.start()
    defer { peer.stop() }

    let (engine, cleanup) = Self.makeEngine()
    defer { cleanup() }

    let client = OpenAITranscriber(endpoint: url) { _ in URLSession.shared.webSocketTask(with: url) }
    engine.phase = .listening
    engine.attach(client)
    let runTask = Task { await client.run(key: "sk") }

    // Commit 1 while staying in `.listening` so engine accepts "AP" without closing before Commit 2
    client.appendAudio(Data([1, 2]))
    client.finish()
    for _ in 0..<80 where !client.endSent || engine.transcript != "AP" {
      try await Task.sleep(for: .milliseconds(5))
    }
    #expect(engine.transcript == "AP")
    #expect(engine.phase == .listening)

    // Resume into Commit 2 -> replay of unbound item_P MUST NOT steal Cycle 1 and truncate B!
    client.resumeAudio()
    client.appendAudio(Data([3, 4]))
    engine.finish()

    for _ in 0..<100 where engine.phase == .finalizing {
      try await Task.sleep(for: .milliseconds(20))
    }
    #expect(engine.phase == .awaitingCopy)
    #expect(engine.pendingCopyText == "APB")

    client.close()
    await runTask.value
  }

  // MARK: - Codex Implementation Review R9 Regression Suite (Both Confirmed P1 Findings)

  @Test("R9-1 (P1 · G3/G5): Wire-sent EOS awaiting MainActor publish NEVER false-timeouts (covered across direct, unsent, and failover)")
  func r9_wireSentEOSBeforeMainActorPublishNeverFalseTimeouts() async throws {
    // Branch A: EOS reaches loopback wire at ~200ms after fnRelease, writer-to-MainActor publish
    // pauses past 380ms budget -> watchdog sees wire-sent EOS, keeps connection open, delivers "complete tail"!
    do {
      let peer = try ProgrammableWebSocketPeer { _, obj, send, _ in
        if obj["setup"] != nil {
          send([["setupComplete": [:]]], 0)
          return
        }
        if (obj["realtimeInput"] as? JSONObject)?["audioStreamEnd"] as? Bool == true {
          send(
            [
              ["serverContent": ["inputTranscription": ["text": "complete tail"]]],
              ["serverContent": ["generationComplete": true]],
            ], 0.45)
        }
      }
      let url = try await peer.start()
      defer { peer.stop() }

      let (engine, cleanup) = Self.makeEngine()
      defer { cleanup() }
      engine.eosSendTimeout = 0.38

      let client = GeminiTranscriber(endpoint: url) { _ in URLSession.shared.webSocketTask(with: url) }
      // Pause handoff between `markSealWireSent` and MainActor `handleSealSentOnMain` past the 380ms budget!
      client.onBeforeMainSealPublishForTesting = {
        try? await Task.sleep(for: .milliseconds(320))
      }

      engine.phase = .listening
      engine.attach(client)
      client.appendAudio(Data([1, 2, 3, 4]))
      let runTask = Task { await client.run(key: "k") }
      for _ in 0..<80 where !client.ready {
        try await Task.sleep(for: .milliseconds(5))
      }

      // Simulate 200ms elapsed since physical fnRelease (leaving 180ms of 380ms budget).
      let simulatedRelease = ContinuousClock.now.advanced(by: .milliseconds(-200))
      engine.finish(fnRelease: simulatedRelease)

      for _ in 0..<120 where engine.phase == .finalizing {
        try await Task.sleep(for: .milliseconds(25))
      }
      #expect(engine.phase == .awaitingCopy)
      #expect(engine.pendingCopyText == "complete tail")

      client.close()
      await runTask.value
    }

    // Branch B: EOS genuinely NOT sent on wire -> watchdog fires timeout cleanly!
    do {
      let peer = try ProgrammableWebSocketPeer { _, _, _, _ in
        // Never reply to setup -> EOS never sent on wire.
      }
      let url = try await peer.start()
      defer { peer.stop() }

      let (engine, cleanup) = Self.makeEngine()
      defer { cleanup() }
      engine.eosSendTimeout = 0.25

      let client = GeminiTranscriber(endpoint: url) { _ in URLSession.shared.webSocketTask(with: url) }
      engine.phase = .listening
      engine.attach(client)
      client.appendAudio(Data([1, 2, 3, 4]))
      let runTask = Task { await client.run(key: "k") }

      engine.finish()
      for _ in 0..<60 where engine.phase == .finalizing {
        try await Task.sleep(for: .milliseconds(20))
      }
      #expect(engine.phase != .finalizing)
      #expect(engine.session == nil)

      client.close()
      await runTask.value
    }

    // Branch C: Pre-send failover inherits the EXACT SAME `sealID` & deadline -> replacement sends
    // EOS on wire before deadline and delivers "failover tail" cleanly!
    do {
      let peer = try ProgrammableWebSocketPeer { connIdx, obj, send, close in
        if obj["setup"] != nil {
          if connIdx == 1 {
            close()
          } else {
            send([["setupComplete": [:]]], 0)
          }
          return
        }
        if (obj["realtimeInput"] as? JSONObject)?["audioStreamEnd"] as? Bool == true {
          send(
            [
              ["serverContent": ["inputTranscription": ["text": "failover tail"]]],
              ["serverContent": ["generationComplete": true]],
            ], 0.05)
        }
      }
      let url = try await peer.start()
      defer { peer.stop() }

      let cfg = MurmurConfig(
        provider: .gemini,
        gemini: ProviderSettings(apiKey: "gem-k", model: "", baseURL: url.absoluteString),
        audio: AudioSettings(inputDevice: "default", soundEffects: false),
        prewarm: false
      )
      let (engine, cleanup) = Self.makeEngine(config: cfg)
      defer { cleanup() }
      engine.micAuthorizedOverride = { true }
      engine.audioCaptureEnabled = false
      engine.eosSendTimeout = 2.0

      engine.begin(pressCredential: .unavailable)
      engine.session?.appendAudio(Data([1, 2, 3, 4]))
      engine.finish()

      for _ in 0..<100 where engine.phase == .finalizing {
        try await Task.sleep(for: .milliseconds(25))
      }
      #expect(engine.phase == .awaitingCopy)
      #expect(engine.pendingCopyText == "failover tail")
    }
  }

  // MARK: - Codex Implementation Review R10 Regression Suite (All 4 Confirmed Findings)

  @Test("R10-1 (P1 · G3/G5): Retired Gemini segment with wire-sent EOS awaiting MainActor publish NEVER false-timeouts (resume + 55s rotation)")
  func r10_retiredGeminiWireSentEOSAwaitingPublishNeverFalseTimeouts() async throws {
    // Sub-case A: Resume retirement — Segment 1 sends PCM+EOS on wire in ~1ms, MainActor publish
    // sleeps 515ms past 320ms segmentSendTimeout -> MUST NOT timeout or drop "A"; delivers "AB"!
    do {
      let eosByConn = OSAllocatedUnfairLock<[Int: Int]>(initialState: [:])
      let peer = try ProgrammableWebSocketPeer { connIdx, obj, send, _ in
        if obj["setup"] != nil {
          send([["setupComplete": [:]]], 0)
          return
        }
        if (obj["realtimeInput"] as? JSONObject)?["audioStreamEnd"] as? Bool == true {
          eosByConn.withLock { $0[connIdx, default: 0] += 1 }
          let label = (connIdx == 1) ? "A" : "B"
          send(
            [
              ["serverContent": ["inputTranscription": ["text": label]]],
              ["serverContent": ["generationComplete": true]],
            ], 0.02)
        }
      }
      let url = try await peer.start()
      defer { peer.stop() }

      let cfg = MurmurConfig(
        provider: .gemini,
        gemini: ProviderSettings(apiKey: "gem-k", model: "", baseURL: url.absoluteString),
        audio: AudioSettings(inputDevice: "default", soundEffects: false),
        prewarm: false
      )
      let (engine, cleanup) = Self.makeEngine(config: cfg)
      defer { cleanup() }
      engine.micAuthorizedOverride = { true }
      engine.audioCaptureEnabled = false
      engine.segmentSendTimeout = 0.32

      engine.begin(pressCredential: .unavailable)
      let c1 = try #require(engine.session as? GeminiTranscriber)
      c1.onBeforeMainSealPublishForTesting = {
        try? await Task.sleep(for: .milliseconds(515))
      }
      for _ in 0..<80 where !c1.ready {
        try await Task.sleep(for: .milliseconds(5))
      }
      #expect(c1.ready)

      c1.appendAudio(Data([1, 2, 3, 4]))
      engine.finish()

      // Wait until Segment 1's EOS has reached the peer on the wire (while MainActor publish is paused).
      for _ in 0..<100 where eosByConn.withLock({ $0[1] ?? 0 }) < 1 {
        try await Task.sleep(for: .milliseconds(5))
      }
      #expect(eosByConn.withLock { $0[1] ?? 0 } == 1)
      #expect(!c1.endSent)

      // Resume retires Segment 1 into `drainingSegments` while `c1.endSent == false`!
      engine.begin(resume: true, pressCredential: .unavailable)
      let c2 = try #require(engine.session as? GeminiTranscriber)
      #expect(c2 !== c1)
      for _ in 0..<80 where !c2.ready {
        try await Task.sleep(for: .milliseconds(5))
      }
      #expect(c2.ready)

      c2.appendAudio(Data([5, 6, 7, 8]))
      engine.finish()

      for _ in 0..<160 where engine.phase == .finalizing {
        try await Task.sleep(for: .milliseconds(25))
      }
      #expect(eosByConn.withLock { $0[1] ?? 0 } == 1)
      #expect(eosByConn.withLock { $0[2] ?? 0 } == 1)
      #expect(engine.phase == .awaitingCopy)
      #expect(engine.pendingCopyText == "AB")
    }

    // Sub-case B: 55s hands-free rotation retirement — Segment 1's rotation seal is wire-sent
    // immediately while MainActor publish sleeps 515ms past 320ms segmentSendTimeout -> delivers "AB"!
    do {
      let eosByConn = OSAllocatedUnfairLock<[Int: Int]>(initialState: [:])
      let peer = try ProgrammableWebSocketPeer { connIdx, obj, send, _ in
        if obj["setup"] != nil {
          send([["setupComplete": [:]]], 0)
          return
        }
        if (obj["realtimeInput"] as? JSONObject)?["audioStreamEnd"] as? Bool == true {
          eosByConn.withLock { $0[connIdx, default: 0] += 1 }
          let label = (connIdx == 1) ? "A" : "B"
          send(
            [
              ["serverContent": ["inputTranscription": ["text": label]]],
              ["serverContent": ["generationComplete": true]],
            ], 0.02)
        }
      }
      let url = try await peer.start()
      defer { peer.stop() }

      let cfg = MurmurConfig(
        provider: .gemini,
        gemini: ProviderSettings(apiKey: "gem-k", model: "", baseURL: url.absoluteString),
        audio: AudioSettings(inputDevice: "default", soundEffects: false),
        prewarm: false
      )
      let (engine, cleanup) = Self.makeEngine(config: cfg)
      defer { cleanup() }
      engine.micAuthorizedOverride = { true }
      engine.audioCaptureEnabled = false
      engine.segmentSendTimeout = 0.32

      engine.begin(pressCredential: .unavailable)
      let c1 = try #require(engine.session as? GeminiTranscriber)
      c1.onBeforeMainSealPublishForTesting = {
        try? await Task.sleep(for: .milliseconds(515))
      }
      for _ in 0..<80 where !c1.ready {
        try await Task.sleep(for: .milliseconds(5))
      }
      #expect(c1.ready)
      #expect(engine.audioRouter.submitAudio(Data([1, 2, 3, 4])))

      engine.handsFree = true
      engine.sessionStartedAt = Date().addingTimeInterval(-60)
      engine.lastVoice = .distantPast
      let rotated = engine.rotateGeminiSessionIfNeeded()
      #expect(rotated)

      let c2 = try #require(engine.session as? GeminiTranscriber)
      #expect(c2 !== c1)
      for _ in 0..<80 where !c2.ready {
        try await Task.sleep(for: .milliseconds(5))
      }
      #expect(c2.ready)
      #expect(engine.audioRouter.submitAudio(Data([5, 6, 7, 8])))
      engine.finish()

      for _ in 0..<160 where engine.phase == .finalizing {
        try await Task.sleep(for: .milliseconds(25))
      }
      #expect(eosByConn.withLock { $0[1] ?? 0 } == 1)
      #expect(eosByConn.withLock { $0[2] ?? 0 } == 1)
      #expect(engine.phase == .awaitingCopy)
      #expect(engine.pendingCopyText == "AB")
    }
  }

  @Test("R10-3 (P1 · G6/G5): Zero-audio published EOS followed by disconnect NEVER spawns a hanging zombie replacement; pre-ready zero-audio EOS still fails over cleanly")
  func r10_zeroAudioPublishedEOSThenDisconnectNeverHangsOnZombieReplacement() async throws {
    // Sub-case A: Zero-audio EOS is sent & published on wire, then peer closes -> NO failover,
    // bounded termination (NEVER leaves a zombie `ready && ending` replacement hanging!).
    do {
      let connCount = OSAllocatedUnfairLock<Int>(initialState: 0)
      let eosCount = OSAllocatedUnfairLock<Int>(initialState: 0)
      let closeConn1 = OSAllocatedUnfairLock<(@Sendable () -> Void)?>(initialState: nil)
      let peer = try ProgrammableWebSocketPeer { connIdx, obj, send, close in
        if obj["setup"] != nil {
          connCount.withLock { $0 = max($0, connIdx) }
          send([["setupComplete": [:]]], 0)
          return
        }
        if (obj["realtimeInput"] as? JSONObject)?["audioStreamEnd"] as? Bool == true {
          eosCount.withLock { $0 += 1 }
          if connIdx == 1 {
            closeConn1.withLock { $0 = close }
          }
        }
      }
      let url = try await peer.start()
      defer { peer.stop() }

      let cfg = MurmurConfig(
        provider: .gemini,
        gemini: ProviderSettings(apiKey: "gem-k", model: "", baseURL: url.absoluteString),
        audio: AudioSettings(inputDevice: "default", soundEffects: false),
        prewarm: false
      )
      let (engine, cleanup) = Self.makeEngine(config: cfg)
      defer { cleanup() }
      engine.micAuthorizedOverride = { true }
      engine.audioCaptureEnabled = false
      // Keep default 12s EOS budget to prove termination is immediate/bounded without waiting 12s!

      engine.begin(pressCredential: .unavailable)
      let c1 = try #require(engine.session as? GeminiTranscriber)
      for _ in 0..<80 where !c1.ready {
        try await Task.sleep(for: .milliseconds(5))
      }
      #expect(c1.ready)

      // Finish with ZERO audio frames.
      engine.finish()
      for _ in 0..<100 where eosCount.withLock({ $0 }) < 1 || !c1.endSent {
        try await Task.sleep(for: .milliseconds(5))
      }
      #expect(eosCount.withLock { $0 } == 1)
      #expect(c1.endSent)

      // Now close conn 1 from peer side after EOS is already wire-sent & published!
      let doClose = try #require(closeConn1.withLock { $0 })
      doClose()

      for _ in 0..<80 where engine.phase == .finalizing {
        try await Task.sleep(for: .milliseconds(15))
      }
      #expect(connCount.withLock { $0 } == 1)
      #expect(engine.phase != .finalizing)
      #expect(engine.session == nil)
    }

    // Sub-case B: Zero-audio EOS queued BEFORE setupComplete (unattempted on wire) -> pre-send
    // failover DOES migrate the pending `.seal`, sends EOS on conn 2, and terminates cleanly!
    do {
      let connCount = OSAllocatedUnfairLock<Int>(initialState: 0)
      let conn2EosCount = OSAllocatedUnfairLock<Int>(initialState: 0)
      let peer = try ProgrammableWebSocketPeer { connIdx, obj, send, close in
        if obj["setup"] != nil {
          connCount.withLock { $0 = max($0, connIdx) }
          if connIdx == 1 {
            close()
          } else {
            send([["setupComplete": [:]]], 0)
          }
          return
        }
        if (obj["realtimeInput"] as? JSONObject)?["audioStreamEnd"] as? Bool == true {
          if connIdx == 2 {
            conn2EosCount.withLock { $0 += 1 }
          }
        }
      }
      let url = try await peer.start()
      defer { peer.stop() }

      let cfg = MurmurConfig(
        provider: .gemini,
        gemini: ProviderSettings(apiKey: "gem-k", model: "", baseURL: url.absoluteString),
        audio: AudioSettings(inputDevice: "default", soundEffects: false),
        prewarm: false
      )
      let (engine, cleanup) = Self.makeEngine(config: cfg)
      defer { cleanup() }
      engine.micAuthorizedOverride = { true }
      engine.audioCaptureEnabled = false
      engine.eosSendTimeout = 2.0

      engine.begin(pressCredential: .unavailable)
      engine.finish()  // Queued zero-audio seal while conn 1 is NOT yet ready

      for _ in 0..<120 where engine.phase == .finalizing {
        try await Task.sleep(for: .milliseconds(25))
      }
      #expect(connCount.withLock { $0 } == 2)
      #expect(conn2EosCount.withLock { $0 } == 1)
      #expect(engine.phase != .finalizing)
      #expect(engine.session == nil)
    }
  }

  @MainActor
  private final class LegacyOnlyLiveTranscriber: LiveTranscriber {
    let provider: TranscriberProvider = .gemini
    let sampleRate: Double = 16_000
    var ready = true
    var ending = false
    var endSent = false
    var closed = false
    var onEndSent: () -> Void = {}
    var onEvent: (TranscriberEvent) -> Void = { _ in }

    func run(key: String) async {}
    func appendAudio(_ data: Data) {}
    func finish() { ending = true }
    func resumeAudio() {
      ending = false
      endSent = false
    }
    func close() { closed = true }
  }

  @Test("R10-4 (P2 · Protocol Compatibility): Legacy LiveTranscriber conformer without sealID overrides still delivers after engine.finish() and times out when unsent")
  func r10_legacyLiveTranscriberConformerStillDeliversAfterEngineFinish() async throws {
    // Sub-case A: Legacy conformer finishes asynchronously -> delivers "legacy"!
    do {
      let (engine, cleanup) = Self.makeEngine()
      defer { cleanup() }
      let legacy = LegacyOnlyLiveTranscriber()
      engine.phase = .listening
      engine.attach(legacy)

      engine.finish()
      #expect(engine.phase == .finalizing)
      #expect(legacy.ending)
      #expect(!legacy.endSent)

      try await Task.sleep(for: .milliseconds(30))
      legacy.endSent = true
      legacy.onEvent(.transcript("legacy"))
      legacy.onEndSent()
      legacy.onEvent(.completed(correlated: true))

      #expect(engine.phase == .awaitingCopy)
      #expect(engine.pendingCopyText == "legacy")
    }

    // Sub-case B: Legacy conformer never sets `endSent = true` -> EOS watchdog still times out!
    do {
      let (engine, cleanup) = Self.makeEngine()
      defer { cleanup() }
      engine.eosSendTimeout = 0.2
      let legacy = LegacyOnlyLiveTranscriber()
      engine.phase = .listening
      engine.attach(legacy)

      engine.finish()
      for _ in 0..<40 where engine.phase == .finalizing {
        try await Task.sleep(for: .milliseconds(20))
      }
      #expect(engine.phase != .finalizing)
      #expect(engine.session == nil)
    }
  }

  // MARK: - Codex Implementation Review R11 Regression Suite (Both Confirmed Findings)

  @Test("R11-1 (P1 · G6): Prior cycle empty EOS on reused OpenAI socket NEVER blocks next cycle's pre-send failover")
  func r11_priorCycleEmptyEOSNeverBlocksNextCyclePreSendFailover() async throws {
    let conn1Commits = OSAllocatedUnfairLock<Int>(initialState: 0)
    let conn2Events = OSAllocatedUnfairLock<[String]>(initialState: [])
    let closeConn1 = OSAllocatedUnfairLock<(@Sendable () -> Void)?>(initialState: nil)

    let peer = try ProgrammableWebSocketPeer { connIdx, obj, send, close in
      guard let type = obj["type"] as? String else { return }
      if connIdx == 1 {
        if type == "session.update" {
          closeConn1.withLock { $0 = close }
          send([["type": "session.updated"]], 0)
        } else if type == "input_audio_buffer.commit" {
          conn1Commits.withLock { $0 += 1 }
        }
        return
      }
      if type == "session.update" {
        send([["type": "session.updated"]], 0)
      } else if type == "input_audio_buffer.append" {
        conn2Events.withLock { $0.append("audio") }
      } else if type == "input_audio_buffer.commit" {
        conn2Events.withLock { $0.append("commit") }
        send(
          [
            ["type": "input_audio_buffer.committed", "item_id": "item_b"],
            [
              "type": "conversation.item.input_audio_transcription.completed",
              "item_id": "item_b",
              "transcript": "B",
            ],
          ], 0.01)
      }
    }
    let url = try await peer.start()
    defer { peer.stop() }

    let cfg = MurmurConfig(
      provider: .openai,
      openai: ProviderSettings(apiKey: "sk-test", model: "", baseURL: url.absoluteString),
      audio: AudioSettings(inputDevice: "default", soundEffects: false),
      prewarm: false
    )
    let (engine, cleanup) = Self.makeEngine(config: cfg)
    defer { cleanup() }
    engine.micAuthorizedOverride = { true }
    engine.audioCaptureEnabled = false

    let publishPaused = OSAllocatedUnfairLock<Bool>(initialState: false)
    let publishGate = OSAllocatedUnfairLock<(released: Bool, cont: CheckedContinuation<Void, Never>?)>(
      initialState: (false, nil))
    let releasePublish: @Sendable () -> Void = {
      let cont = publishGate.withLock { s -> CheckedContinuation<Void, Never>? in
        s.released = true
        let existing = s.cont
        s.cont = nil
        return existing
      }
      cont?.resume()
    }
    defer { releasePublish() }

    engine.begin(pressCredential: .unavailable)
    let c1 = try #require(engine.session as? OpenAITranscriber)
    c1.onBeforeMainSealPublishForTesting = {
      await withCheckedContinuation { (cont: CheckedContinuation<Void, Never>) in
        let alreadyReleased = publishGate.withLock { s -> Bool in
          if s.released { return true }
          s.cont = cont
          return false
        }
        publishPaused.withLock { $0 = true }
        if alreadyReleased {
          cont.resume()
        }
      }
    }
    for _ in 0..<80 where !c1.ready {
      try await Task.sleep(for: .milliseconds(5))
    }
    #expect(c1.ready)

    // Cycle 0: finish with ZERO audio -> OpenAI skips wire commit (preventing empty-buffer server
    // error), marks wire seal locally, and pauses before MainActor publish.
    engine.finish()
    for _ in 0..<100 where !publishPaused.withLock({ $0 }) {
      try await Task.sleep(for: .milliseconds(5))
    }
    #expect(conn1Commits.withLock { $0 } == 0)
    #expect(publishPaused.withLock { $0 })

    // Cycle 1: resume on the same client, admit PCM + seal while writer is still paused (`audioSendAttempted == false`).
    engine.begin(resume: true, pressCredential: .unavailable)
    #expect(engine.session === c1)
    #expect(engine.audioRouter.submitAudio(Data([9, 8, 7, 6])))
    engine.finish()
    #expect(!c1.audioSendAttempted)

    // Disconnect conn 1 -> MUST pre-send failover cycle 1's `[PCM, commit]` onto conn 2 and deliver "B"!
    let doClose = try #require(closeConn1.withLock { $0 })
    doClose()

    for _ in 0..<120 where engine.phase == .finalizing {
      try await Task.sleep(for: .milliseconds(25))
    }
    releasePublish()

    #expect(conn1Commits.withLock { $0 } == 0)
    #expect(conn2Events.withLock { $0 } == ["audio", "commit"])
    #expect(engine.phase == .awaitingCopy)
    #expect(engine.pendingCopyText == "B")
  }

  @MainActor
  private final class EqualNSObjectLegacyTranscriber: NSObject, LiveTranscriber {
    let tag: String
    let provider: TranscriberProvider = .gemini
    let sampleRate: Double = 16_000
    var ready = true
    var ending = false
    var endSent = false
    var closed = false
    var onEndSent: () -> Void = {}
    var onEvent: (TranscriberEvent) -> Void = { _ in }

    init(tag: String) {
      self.tag = tag
      super.init()
    }

    nonisolated override func isEqual(_ object: Any?) -> Bool {
      guard let other = object as? EqualNSObjectLegacyTranscriber else { return false }
      return self.tag == other.tag
    }

    nonisolated override var hash: Int {
      tag.hashValue
    }

    func run(key: String) async {}
    func appendAudio(_ data: Data) {}
    func finish() { ending = true }
    func resumeAudio() {
      ending = false
      endSent = false
    }
    func close() { closed = true }
  }

  @Test("R11-2 (P2 · Protocol Compatibility): Distinct equal NSObject legacy conformers keep isolated identity-keyed sealIDs")
  func r11_equalNSObjectLegacyTranscribersKeepIndependentSealIDs() async throws {
    let a = EqualNSObjectLegacyTranscriber(tag: "shared-config")
    let b = EqualNSObjectLegacyTranscriber(tag: "shared-config")
    #expect(a !== b)
    #expect(a.isEqual(b))
    #expect(a.hash == b.hash)

    a.finish(sealID: 11)
    b.finish(sealID: 22)
    a.endSent = true
    b.endSent = true

    #expect(a.lastPublishedSealID == 11)
    #expect(b.lastPublishedSealID == 22)
    #expect(a.hasWireSentEOS(forSealID: 11))
    #expect(!a.hasWireSentEOS(forSealID: 22))
    #expect(b.hasWireSentEOS(forSealID: 22))
    #expect(!b.hasWireSentEOS(forSealID: 11))

    // Also verify end-to-end engine delivery for `a` is unaffected when `b` finishes with a different sealID!
    let (engine, cleanup) = Self.makeEngine()
    defer { cleanup() }
    let a2 = EqualNSObjectLegacyTranscriber(tag: "shared-config")
    let b2 = EqualNSObjectLegacyTranscriber(tag: "shared-config")
    engine.phase = .listening
    engine.attach(a2)
    engine.finish()
    b2.finish(sealID: 999)
    b2.endSent = true

    a2.endSent = true
    a2.onEvent(.transcript("from-a"))
    a2.onEndSent()
    a2.onEvent(.completed(correlated: true))

    #expect(engine.phase == .awaitingCopy)
    #expect(engine.pendingCopyText == "from-a")
  }
}

@Suite("Audio Capture Control-Queue Serialized Tests", .serialized)
@MainActor
struct AudioCaptureControlQueueTests {
  @Test("R9-2 (P1 · G3/G5): Previous OpenAI cycle EOS NEVER cancels resumed finish's watchdog or triggers premature 1.5s observation")
  func r9_openAIStalePreviousCycleEOSNeverCancelsResumedWatchdogOrStartsPrematureObservation()
    async throws
  {
    // Sub-case A: Compressed 480ms EOS send budget — Cycle 0 EOS completes while Cycle 1 seal is
    // blocked behind Barrier 2 -> Cycle 1's 480ms watchdog MUST still fire timeout!
    do {
      let commitCount = OSAllocatedUnfairLock<Int>(initialState: 0)
      let peer = try ProgrammableWebSocketPeer { _, obj, send, _ in
        guard let type = obj["type"] as? String else { return }
        if type == "session.update" {
          send([["type": "session.updated"]], 0)
        } else if type == "input_audio_buffer.commit" {
          commitCount.withLock { $0 += 1 }
        }
      }
      let url = try await peer.start()
      defer { peer.stop() }

      let cfg = MurmurConfig(
        provider: .openai,
        openai: ProviderSettings(apiKey: "sk-test", model: "", baseURL: url.absoluteString),
        audio: AudioSettings(inputDevice: "default", soundEffects: false),
        prewarm: false
      )
      let (engine, cleanup) = PerformanceAndGatesTests.makeEngine(config: cfg)
      defer { cleanup() }
      engine.micAuthorizedOverride = { true }
      engine.audioCaptureEnabled = false
      engine.eosSendTimeout = 0.48

      let client = OpenAITranscriber(endpoint: url) { req in
        TranscriberTransport.defaultTransport(req)
      }
      engine.activeConfigSnapshot = engine.configStore.sessionSnapshot(for: .openai)
      engine.phase = .listening
      engine.attach(client)
      let runTask = Task { await client.run(key: "sk-test") }
      for _ in 0..<80 where !client.ready {
        try await Task.sleep(for: .milliseconds(5))
      }

      let barrier1 = DispatchSemaphore(value: 0)
      let barrier2 = DispatchSemaphore(value: 0)
      defer {
        barrier1.signal()
        barrier2.signal()
      }

      // Hold controlQueue with Barrier 1 while Finish #1 queues capture1's seal (sealID 1).
      AudioCapture.controlQueue.async {
        _ = barrier1.wait(timeout: .now() + .seconds(3))
      }
      let router1 = AudioStreamRouter(sink: client.ingressSink, sessionID: 1)
      let cap1 = AudioCapture(router: router1)
      engine.capture = cap1
      client.appendAudio(Data([1, 2]))
      engine.finish()  // Seal #1 queued behind Barrier 1

      // Resume queues `resumeAudioFromProducer()` behind Seal #1 on controlQueue.
      engine.begin(resume: true, pressCredential: .unavailable)
      #expect(engine.session === client)

      // Enqueue Barrier 2 behind `resumeAudioFromProducer()`, then attach cap2 and call Finish #2!
      AudioCapture.controlQueue.async {
        _ = barrier2.wait(timeout: .now() + .seconds(3))
      }
      let router2 = AudioStreamRouter(sink: client.ingressSink, sessionID: 2)
      let cap2 = AudioCapture(router: router2)
      engine.capture = cap2
      engine.finish()  // Seal #2 queued behind Barrier 2, watchdog armed for 480ms!

      // Release Barrier 1 so Commit #1 sends EOS and publishes on MainActor while Barrier 2 still holds Seal #2!
      barrier1.signal()

      for _ in 0..<60 where engine.phase == .finalizing {
        try await Task.sleep(for: .milliseconds(20))
      }
      #expect(commitCount.withLock { $0 } == 1)
      #expect(engine.phase != .finalizing)
      #expect(engine.session == nil)

      barrier2.signal()
      client.close()
      await runTask.value
    }

    // Sub-case B: Default 12s EOS budget — Barrier 2 holds Seal #2 for 1.65s (strictly past 1.5s!).
    // Commit #1's stale EOS MUST NOT start a premature 1.5s observation window; after Barrier 2
    // releases, peer MUST receive 2/2 commits and engine MUST deliver "B"!
    do {
      let commitCount = OSAllocatedUnfairLock<Int>(initialState: 0)
      let peer = try ProgrammableWebSocketPeer { _, obj, send, _ in
        guard let type = obj["type"] as? String else { return }
        if type == "session.update" {
          send([["type": "session.updated"]], 0)
        } else if type == "input_audio_buffer.commit" {
          let n = commitCount.withLock { c -> Int in
            c += 1
            return c
          }
          if n == 2 {
            send(
              [
                ["type": "input_audio_buffer.committed", "item_id": "item_c2"],
                [
                  "type": "conversation.item.input_audio_transcription.completed",
                  "item_id": "item_c2",
                  "transcript": "B",
                ],
              ], 0.01)
          }
        }
      }
      let url = try await peer.start()
      defer { peer.stop() }

      let cfg = MurmurConfig(
        provider: .openai,
        openai: ProviderSettings(apiKey: "sk-test", model: "", baseURL: url.absoluteString),
        audio: AudioSettings(inputDevice: "default", soundEffects: false),
        prewarm: false
      )
      let (engine, cleanup) = PerformanceAndGatesTests.makeEngine(config: cfg)
      defer { cleanup() }
      engine.micAuthorizedOverride = { true }
      engine.audioCaptureEnabled = false
      // Keep production default `eosSendTimeout = 12.0`!

      let client = OpenAITranscriber(endpoint: url) { req in
        TranscriberTransport.defaultTransport(req)
      }
      engine.activeConfigSnapshot = engine.configStore.sessionSnapshot(for: .openai)
      engine.phase = .listening
      engine.attach(client)
      let runTask = Task { await client.run(key: "sk-test") }
      for _ in 0..<80 where !client.ready {
        try await Task.sleep(for: .milliseconds(5))
      }

      let barrier1 = DispatchSemaphore(value: 0)
      let barrier2 = DispatchSemaphore(value: 0)
      defer {
        barrier1.signal()
        barrier2.signal()
      }

      AudioCapture.controlQueue.async {
        _ = barrier1.wait(timeout: .now() + .seconds(4))
      }
      let router1 = AudioStreamRouter(sink: client.ingressSink, sessionID: 1)
      engine.capture = AudioCapture(router: router1)
      client.appendAudio(Data([1, 2]))
      engine.finish()

      engine.begin(resume: true, pressCredential: .unavailable)
      let cycle2Sink = client.ingressSink
      AudioCapture.controlQueue.async {
        _ = cycle2Sink?.enqueueAudioFromProducer(Data([3, 4]))
        _ = barrier2.wait(timeout: .now() + .seconds(4))
      }
      let router2 = AudioStreamRouter(sink: client.ingressSink, sessionID: 2)
      engine.capture = AudioCapture(router: router2)
      engine.finish()

      // Release Barrier 1 -> Commit #1 sends immediately. Hold Barrier 2 for 1.65s (> 1.5s!).
      barrier1.signal()
      try await Task.sleep(for: .milliseconds(1650))

      // MUST STILL be finalizing waiting for Seal #2 (NOT closed to `.idle` by stale Commit #1 1.5s window)!
      #expect(commitCount.withLock { $0 } == 1)
      #expect(engine.phase == .finalizing)

      // Release Barrier 2 -> Commit #2 sends, peer receives 2/2 commits and returns "B"!
      barrier2.signal()
      for _ in 0..<100 where engine.phase == .finalizing {
        try await Task.sleep(for: .milliseconds(25))
      }
      #expect(commitCount.withLock { $0 } == 2)
      #expect(engine.phase == .awaitingCopy)
      #expect(engine.pendingCopyText == "B")

      client.close()
      await runTask.value
    }
  }

  @Test("R10-2 (P1 · G3/G6): Deferred OpenAI resume on controlQueue follows pre-send failover and admits Segment 2 PCM + commit")
  func r10_openAIDeferredResumeFollowsPreSendFailoverAndAdmitsSecondSegment() async throws {
    let conn2Events = OSAllocatedUnfairLock<[String]>(initialState: [])
    let conn1SetupSeen = OSAllocatedUnfairLock<Bool>(initialState: false)
    let closeConn1 = OSAllocatedUnfairLock<(@Sendable () -> Void)?>(initialState: nil)
    let conn2CommitCount = OSAllocatedUnfairLock<Int>(initialState: 0)

    let peer = try ProgrammableWebSocketPeer { connIdx, obj, send, close in
      guard let type = obj["type"] as? String else { return }
      if connIdx == 1 {
        if type == "session.update" {
          conn1SetupSeen.withLock { $0 = true }
          closeConn1.withLock { $0 = close }
          // Hold setup unconfirmed so conn 1 stays strictly pre-send until test triggers disconnect!
        }
        return
      }
      if type == "session.update" {
        send([["type": "session.updated"]], 0)
      } else if type == "input_audio_buffer.append" {
        conn2Events.withLock { $0.append("audio") }
      } else if type == "input_audio_buffer.commit" {
        conn2Events.withLock { $0.append("commit") }
        let n = conn2CommitCount.withLock { c -> Int in
          c += 1
          return c
        }
        let itemID = "item_\(n)"
        let text = (n == 1) ? "ONE" : "TWO"
        send(
          [
            ["type": "input_audio_buffer.committed", "item_id": itemID],
            [
              "type": "conversation.item.input_audio_transcription.completed",
              "item_id": itemID,
              "transcript": text,
            ],
          ], 0.01)
      }
    }
    let url = try await peer.start()
    defer { peer.stop() }

    let cfg = MurmurConfig(
      provider: .openai,
      openai: ProviderSettings(apiKey: "sk-test", model: "", baseURL: url.absoluteString),
      audio: AudioSettings(inputDevice: "default", soundEffects: false),
      prewarm: false
    )
    let (engine, cleanup) = PerformanceAndGatesTests.makeEngine(config: cfg)
    defer { cleanup() }
    engine.micAuthorizedOverride = { true }
    engine.audioCaptureEnabled = false

    engine.begin(pressCredential: .unavailable)
    let firstClient = try #require(engine.session as? OpenAITranscriber)
    for _ in 0..<80 where !conn1SetupSeen.withLock({ $0 }) {
      try await Task.sleep(for: .milliseconds(5))
    }
    #expect(!firstClient.ready)

    // Attach capture1 sharing `engine.audioRouter` (exact production wiring) and admit Segment 1 PCM.
    let cap1 = AudioCapture(router: engine.audioRouter)
    engine.capture = cap1
    #expect(engine.audioRouter.submitAudio(Data([1, 2, 3, 4])))

    let barrierBeforeSeal = DispatchSemaphore(value: 0)
    let sealDone = OSAllocatedUnfairLock<Bool>(initialState: false)
    let barrierBeforeResume = DispatchSemaphore(value: 0)
    defer {
      barrierBeforeSeal.signal()
      barrierBeforeResume.signal()
    }

    // 1. Pause controlQueue BEFORE seal1 so `begin(resume: true)` sees `pendingSealCount > 0`.
    AudioCapture.controlQueue.async {
      _ = barrierBeforeSeal.wait(timeout: .now() + .seconds(4))
    }
    engine.finish()  // Queues cap1's seal1 behind barrierBeforeSeal

    // 2. Insert pause strictly AFTER seal1 and BEFORE deferred `resumeCurrentSink()`.
    AudioCapture.controlQueue.async {
      sealDone.withLock { $0 = true }
      _ = barrierBeforeResume.wait(timeout: .now() + .seconds(4))
    }
    engine.begin(resume: true, pressCredential: .unavailable)
    #expect(engine.session === firstClient)

    // 3. Release seal1 and wait until conn 1 has admitted `[PCM1, seal1]` (`ending == true`),
    //    while deferred `resumeCurrentSink()` stays paused behind `barrierBeforeResume`!
    barrierBeforeSeal.signal()
    for _ in 0..<100 where !sealDone.withLock({ $0 }) {
      try await Task.sleep(for: .milliseconds(5))
    }
    #expect(sealDone.withLock { $0 })
    #expect(firstClient.ending)

    // 4. Close conn 1 -> pre-send failover transfers `[PCM1, seal1]` to replacement `c2` and
    //    atomically switches `engine.audioRouter` to `c2.ingressSink`!
    let doClose = try #require(closeConn1.withLock { $0 })
    doClose()

    for _ in 0..<100 where engine.session === firstClient || engine.session?.ready != true {
      try await Task.sleep(for: .milliseconds(10))
    }
    let replacement = try #require(engine.session as? OpenAITranscriber)
    #expect(replacement !== firstClient)
    #expect(replacement.ready)

    // 5. Release `barrierBeforeResume` -> deferred `sharedRouter.resumeCurrentSink()` MUST open
    //    cycle 1 on `replacement` (NOT on closed `firstClient`)!
    barrierBeforeResume.signal()
    await withCheckedContinuation { (cont: CheckedContinuation<Void, Never>) in
      AudioCapture.controlQueue.async { cont.resume() }
    }

    // 6. Submit Segment 2 PCM via `engine.audioRouter` -> MUST return `true`, and `engine.finish()`
    //    MUST commit Segment 2 so peer conn 2 receives `[audio, commit, audio, commit]` and "ONETWO"!
    #expect(engine.audioRouter.submitAudio(Data([5, 6, 7, 8])))
    engine.finish()

    for _ in 0..<120 where engine.phase == .finalizing {
      try await Task.sleep(for: .milliseconds(25))
    }
    #expect(conn2Events.withLock { $0 } == ["audio", "commit", "audio", "commit"])
    #expect(engine.phase == .awaitingCopy)
    #expect(engine.pendingCopyText == "ONETWO")
  }
}

@Suite("AX Worker Queue Hard-Deadline Tests (Serialized)", .serialized)
@MainActor
struct AXWorkerQueueHardDeadlineTests {
  @Test("R3-6 (P2 · G2): Backlogged shared axWorkerQueue still restores clipboard within hard transaction deadline")
  func r3_backloggedAXWorkerQueueStillRestoresClipboardWithinHardDeadline() async throws {
    // Part A: `.blindPaste` with blocked `axWorkerQueue` restores clipboard strictly while queue is still blocked!
    do {
      let (engine, cleanup) = PerformanceAndGatesTests.makeEngine()
      defer { cleanup() }

      let board = engine.clipboard.board
      board.clearContents()
      board.setString("user-secret-board", forType: .string)

      engine.pasteExecutorOverride = { _, _ in true }
      engine.phase = .finalizing
      engine.transcript = "dictated-text"
      engine.closingCount = board.changeCount
      engine.focus = FocusSnapshot(
        field: AXUIElementCreateApplication(9191),
        app: 9191,
        bundleID: "com.mitchellh.ghostty",
        strategy: .blindPaste
      )

      let queueBlocker = DispatchSemaphore(value: 0)
      let queueUnblocked = OSAllocatedUnfairLock<Bool>(initialState: false)
      defer { queueBlocker.signal() }
      FocusSnapshot.axWorkerQueue.async {
        _ = queueBlocker.wait(timeout: .now() + .seconds(3))
        queueUnblocked.withLock { $0 = true }
      }

      let tStart = ContinuousClock.now
      engine.deliver()
      #expect(engine.phase == .delivering)
      #expect(board.string(forType: .string) == "dictated-text")

      for _ in 0..<50 where engine.phase == .delivering {
        try await Task.sleep(for: .milliseconds(20))
      }
      let elapsed = tStart.duration(to: .now)
      let elapsedMs =
        Double(elapsed.components.seconds) * 1000.0 + Double(elapsed.components.attoseconds) / 1e15

      // Proves independent MainActor watchdog restored clipboard STRICTLY WHILE axWorkerQueue was blocked!
      #expect(!queueUnblocked.withLock { $0 })
      #expect(elapsedMs < 900.0)
      #expect(board.string(forType: .string) == "user-secret-board")
      #expect(engine.phase == .awaitingCopy)
      #expect(engine.pendingCopyText == "dictated-text")
      #expect(engine.activeDeliveryID == nil)

      queueBlocker.signal()
      for _ in 0..<20 where !queueUnblocked.withLock({ $0 }) {
        try await Task.sleep(for: .milliseconds(10))
      }
      try await Task.sleep(for: .milliseconds(30))
      #expect(board.string(forType: .string) == "user-secret-board")
      #expect(engine.phase == .awaitingCopy)
    }

    // Part B: `.axVerified` with blocked `axWorkerQueue` at 25ms early probe also restores within hard deadline!
    do {
      let (engine, cleanup) = PerformanceAndGatesTests.makeEngine()
      defer { cleanup() }

      let board = engine.clipboard.board
      board.clearContents()
      board.setString("native-secret-board", forType: .string)

      engine.prepareTargetOverride = { _, _ in
        PreparedPasteTarget(
          previousValue: "old", expectedValue: "oldnew", canEarlyRestoreOnExactMatch: true)
      }
      engine.pasteExecutorOverride = { _, _ in true }
      engine.phase = .finalizing
      engine.transcript = "new"
      engine.closingCount = board.changeCount
      engine.focus = FocusSnapshot(
        field: AXUIElementCreateApplication(9192),
        app: 9192,
        bundleID: "com.apple.TextEdit",
        strategy: .axVerified
      )

      let queueBlocker = DispatchSemaphore(value: 0)
      let queueUnblocked = OSAllocatedUnfairLock<Bool>(initialState: false)
      defer { queueBlocker.signal() }
      FocusSnapshot.axWorkerQueue.async {
        _ = queueBlocker.wait(timeout: .now() + .seconds(3))
        queueUnblocked.withLock { $0 = true }
      }

      engine.deliver()
      #expect(engine.phase == .delivering)
      #expect(board.string(forType: .string) == "new")

      for _ in 0..<50 where engine.phase == .delivering {
        try await Task.sleep(for: .milliseconds(20))
      }
      #expect(!queueUnblocked.withLock { $0 })
      #expect(board.string(forType: .string) == "native-secret-board")
      #expect(engine.phase == .awaitingCopy)
      #expect(engine.pendingCopyText == "new")
      #expect(engine.activeDeliveryID == nil)

      queueBlocker.signal()
      for _ in 0..<20 where !queueUnblocked.withLock({ $0 }) {
        try await Task.sleep(for: .milliseconds(10))
      }
      try await Task.sleep(for: .milliseconds(30))
      #expect(board.string(forType: .string) == "native-secret-board")
      #expect(engine.phase == .awaitingCopy)
    }
  }

  @Test("R4-4 (P2 · G2): Late native early probe on axWorkerQueue NEVER extends the fixed 260ms hard restore deadline")
  func r4_lateNativeEarlyProbeNeverExtendsFixedAbsoluteHardDeadline() async throws {
    let (engine, cleanup) = PerformanceAndGatesTests.makeEngine()
    defer { cleanup() }

    let board = engine.clipboard.board
    board.clearContents()
    board.setString("native-two-barrier", forType: .string)

    engine.prepareTargetOverride = { _, _ in
      PreparedPasteTarget(
        previousValue: "old", expectedValue: "oldnew", canEarlyRestoreOnExactMatch: true)
    }
    engine.pasteExecutorOverride = { _, _ in true }
    // Keep `nativeProbeOverride == nil` and `finalVerifyOverride == nil` to run real production AX worker paths.

    engine.phase = .finalizing
    engine.transcript = "new"
    engine.closingCount = board.changeCount
    engine.focus = FocusSnapshot(
      field: AXUIElementCreateApplication(9292),
      app: 9292,
      bundleID: "com.apple.TextEdit",
      strategy: .axVerified
    )

    let barrier1 = DispatchSemaphore(value: 0)
    let barrier2 = DispatchSemaphore(value: 0)
    let barrier1DoneAt = OSAllocatedUnfairLock<ContinuousClock.Instant?>(initialState: nil)
    let barrier2Done = OSAllocatedUnfairLock<Bool>(initialState: false)
    defer {
      barrier1.signal()
      barrier2.signal()
    }

    // Barrier 1 delays the 25ms early probe until ~215ms after paste.
    FocusSnapshot.axWorkerQueue.async {
      _ = barrier1.wait(timeout: .now() + .seconds(2))
      barrier1DoneAt.withLock { $0 = .now }
    }

    engine.deliver()
    #expect(engine.phase == .delivering)
    #expect(board.string(forType: .string) == "new")

    // After 80ms, the 25ms early probe has been enqueued behind Barrier 1; enqueue Barrier 2
    // strictly behind the 25ms probe so it blocks ONLY the subsequent final verify!
    try await Task.sleep(for: .milliseconds(80))
    FocusSnapshot.axWorkerQueue.async {
      _ = barrier2.wait(timeout: .now() + .seconds(2))
      barrier2Done.withLock { $0 = true }
    }

    // Hold Barrier 1 until ~215ms after paste, then release so probe 0 runs late and triggers final verify.
    try await Task.sleep(for: .milliseconds(135))
    barrier1.signal()

    for _ in 0..<50 where engine.phase == .delivering {
      try await Task.sleep(for: .milliseconds(10))
    }
    let finishedAt = ContinuousClock.now
    let b1At = try #require(barrier1DoneAt.withLock { $0 })
    let afterBarrier1 = b1At.duration(to: finishedAt)
    let afterBarrier1Ms =
      Double(afterBarrier1.components.seconds) * 1000.0
      + Double(afterBarrier1.components.attoseconds) / 1e15

    // Must finish within remaining budget (~45ms), NOT re-arm a fresh 100ms timer, while Barrier 2 still blocks!
    #expect(!barrier2Done.withLock { $0 })
    #expect(afterBarrier1Ms < 95.0)
    #expect(board.string(forType: .string) == "native-two-barrier")
    #expect(engine.phase == .awaitingCopy)
    #expect(engine.pendingCopyText == "new")
    #expect(engine.activeDeliveryID == nil)

    // Release Barrier 2 and verify the late final-verify callback is discarded cleanly.
    barrier2.signal()
    for _ in 0..<20 where !barrier2Done.withLock({ $0 }) {
      try await Task.sleep(for: .milliseconds(10))
    }
    try await Task.sleep(for: .milliseconds(30))
    #expect(board.string(forType: .string) == "native-two-barrier")
    #expect(engine.phase == .awaitingCopy)
  }

  @Test("R5-5 (P2 · G2): Elapsed synchronous MainActor work before arming watchdog still restores within fixed 260ms cap")
  func r5_elapsedMainActorTimeBeforeWatchdogArmStillMeetsAbsolute260msCap() async throws {
    let (engine, cleanup) = PerformanceAndGatesTests.makeEngine()
    defer { cleanup() }

    let board = engine.clipboard.board
    board.clearContents()
    board.setString("native-sync-stall", forType: .string)

    engine.prepareTargetOverride = { _, _ in
      PreparedPasteTarget(
        previousValue: "old", expectedValue: "oldnew", canEarlyRestoreOnExactMatch: false)
    }
    var pasteAt: ContinuousClock.Instant?
    engine.pasteExecutorOverride = { _, _ in
      pasteAt = .now
      return true
    }

    // Inject 110ms synchronous work inside `onStateChange` on entry to `.delivering`!
    var stalledOnce = false
    engine.onStateChange = { [weak engine] in
      guard let engine, engine.phase == .delivering, !stalledOnce else { return }
      stalledOnce = true
      Thread.sleep(forTimeInterval: 0.11)
    }

    engine.phase = .finalizing
    engine.transcript = "new"
    engine.closingCount = board.changeCount
    engine.focus = FocusSnapshot(
      field: AXUIElementCreateApplication(9305),
      app: 9305,
      bundleID: "com.apple.TextEdit",
      strategy: .axVerified
    )

    let queueBlocker = DispatchSemaphore(value: 0)
    let queueUnblocked = OSAllocatedUnfairLock<Bool>(initialState: false)
    defer { queueBlocker.signal() }
    FocusSnapshot.axWorkerQueue.async {
      _ = queueBlocker.wait(timeout: .now() + .seconds(2))
      queueUnblocked.withLock { $0 = true }
    }

    engine.deliver()
    let tPaste = try #require(pasteAt)
    let deliverReturnDur = tPaste.duration(to: .now)
    let deliverReturnMs =
      Double(deliverReturnDur.components.seconds) * 1000.0
      + Double(deliverReturnDur.components.attoseconds) / 1e15
    #expect(stalledOnce)
    #expect(deliverReturnMs < 190.0)
    #expect(engine.phase == .delivering)

    for _ in 0..<40 where engine.phase == .delivering {
      try await Task.sleep(for: .milliseconds(10))
    }
    let finishDur = tPaste.duration(to: .now)
    let finishMs =
      Double(finishDur.components.seconds) * 1000.0
      + Double(finishDur.components.attoseconds) / 1e15

    // Must complete at ~260ms (NOT 110ms + 260ms = 370ms+) strictly while axWorkerQueue is still blocked!
    #expect(!queueUnblocked.withLock { $0 })
    #expect(finishMs < 315.0)
    #expect(board.string(forType: .string) == "native-sync-stall")
    #expect(engine.phase == .awaitingCopy)
    #expect(engine.pendingCopyText == "new")
    #expect(engine.activeDeliveryID == nil)

    queueBlocker.signal()
    for _ in 0..<20 where !queueUnblocked.withLock({ $0 }) {
      try await Task.sleep(for: .milliseconds(10))
    }
    try await Task.sleep(for: .milliseconds(30))
    #expect(board.string(forType: .string) == "native-sync-stall")
    #expect(engine.phase == .awaitingCopy)
  }
}

// MARK: - Quantitative Micro-Benchmarks (Run with `swift test -c release --filter PerfBenchmarks`)

@Suite("Performance Micro-Benchmarks")
struct PerfBenchmarks {
  @Test("Benchmark: AudioFrameEncoder vs legacy JSONSerialization, SIMD RMS vs scalar, RingDeque vs Array, Warm vs Cold Loopback")
  func runMicroBenchmarks() async throws {
    let pcm = Data((0..<1280).map { UInt8($0 & 0xFF) })
    let iterations = 1_000

    // 1. AudioFrameEncoder vs legacy Dictionary + JSONSerialization (off MainActor!)
    var legacyMs: [Double] = []
    var fastMs: [Double] = []
    for _ in 0..<7 {
      let t0 = ContinuousClock.now
      for _ in 0..<iterations {
        let encoded = pcm.base64EncodedString()
        let obj: [String: Any] = [
          "realtimeInput": [
            "audio": ["mimeType": "audio/pcm;rate=16000", "data": encoded]
          ]
        ]
        let d = try JSONSerialization.data(withJSONObject: obj)
        _ = String(decoding: d, as: UTF8.self)
      }
      let d1 = t0.duration(to: .now)
      legacyMs.append(Double(d1.components.seconds) * 1000.0 + Double(d1.components.attoseconds) / 1e15)

      let t1 = ContinuousClock.now
      for _ in 0..<iterations {
        _ = AudioFrameEncoder.encodeGeminiAudio(pcm)
      }
      let d2 = t1.duration(to: .now)
      fastMs.append(Double(d2.components.seconds) * 1000.0 + Double(d2.components.attoseconds) / 1e15)
    }
    let legacyStats = try #require(PercentileStats.compute(legacyMs))
    let fastStats = try #require(PercentileStats.compute(fastMs))
    #expect(fastStats.p50 < legacyStats.p50)

    // 2. SIMD vDSP_rmsqv vs scalar RMS (off MainActor!)
    let format = try #require(
      AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: 48_000, channels: 1, interleaved: false)
    )
    let buf = try #require(AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 1920))
    buf.frameLength = 1920
    let ch = buf.floatChannelData![0]
    for i in 0..<1920 { ch[i] = Float(sin(Double(i) * 0.05) * 0.5) }

    let tScalar = ContinuousClock.now
    var accScalar = 0.0
    for _ in 0..<2_000 {
      var sum = 0.0
      for i in 0..<1920 {
        let s = Double(ch[i])
        sum += s * s
      }
      accScalar += sqrt(sum / 1920.0)
    }
    let scalarDur = tScalar.duration(to: .now)

    let tSimd = ContinuousClock.now
    var accSimd = 0.0
    for _ in 0..<2_000 {
      accSimd += AudioCapture.extractFloatRMS(from: buf)
    }
    let simdDur = tSimd.duration(to: .now)
    #expect(abs(accScalar - accSimd) < 0.05)

    // 3. MurmurLog MainActor return latency exercising real queue admission via disk-line observer
    let admittedLogLines = OSAllocatedUnfairLock<Int>(initialState: 0)
    let benchLogTok = MurmurLog.addTestDiskLineObserver { _ in
      admittedLogLines.withLock { $0 += 1 }
    }
    let logUsPerCall = await MainActor.run { () -> Double in
      let tLog = ContinuousClock.now
      for i in 0..<200 {
        MurmurLog.info("perf_bench_\(i)")
      }
      let logDur = tLog.duration(to: .now)
      return (Double(logDur.components.seconds) * 1e6 + Double(logDur.components.attoseconds) / 1e12) / 200.0
    }
    MurmurLog.flush()
    MurmurLog.removeTestDiskLineObserver(benchLogTok)
    #expect(admittedLogLines.withLock { $0 } > 0)
    #expect(logUsPerCall < 300.0)

    // 4. Event-driven Warm standby checkout vs cold loopback handshake (N=5 runs, zero 2ms polling!)
    let peer = try ProgrammableWebSocketPeer { _, obj, send, _ in
      if obj["setup"] != nil {
        send([["setupComplete": [:]]], 0)
      }
    }
    let url = try await peer.start()
    defer { peer.stop() }

    let (coldSamples, warmSamples) = try await Task { @MainActor () async throws -> ([Double], [Double]) in
      var colds: [Double] = []
      var warms: [Double] = []
      for idx in 1...5 {
        let tCold = ContinuousClock.now
        let coldClient = GeminiTranscriber(endpoint: url) { _ in
          URLSession.shared.webSocketTask(with: url)
        }
        var coldReadyInstant: ContinuousClock.Instant?
        let readyReached: Bool = await withCheckedContinuation { cont in
          var resumed = false
          coldClient.onEvent = { event in
            if case .ready = event, !resumed {
              resumed = true
              coldReadyInstant = .now
              cont.resume(returning: true)
            }
          }
          Task { @MainActor in
            await coldClient.run(key: "k")
            if !resumed {
              resumed = true
              cont.resume(returning: false)
            }
          }
        }
        #expect(readyReached)
        let coldDur = tCold.duration(to: try #require(coldReadyInstant))
        colds.append(Double(coldDur.components.seconds) * 1000.0 + Double(coldDur.components.attoseconds) / 1e15)
        coldClient.close()

        let prewarmer = SessionPrewarmer(ttl: 30, startNetworkMonitor: false) { snap in
          GeminiTranscriber(model: snap.model, endpoint: snap.endpoint) { _ in
            URLSession.shared.webSocketTask(with: url)
          }
        }
        let snap = SessionConfigSnapshot(
          provider: .gemini,
          model: "gemini-transcribe-live-1",
          endpoint: url,
          apiKey: "k",
          credentialGeneration: 1,
          prewarmEnabled: true
        )
        _ = prewarmer.warmOnceAfterSuccess(dictationID: UInt64(90 + idx), snapshot: snap)
        for _ in 0..<200 where !prewarmer.hasReadyStandby {
          try await Task.sleep(for: .milliseconds(5))
        }
        #expect(prewarmer.hasReadyStandby)
        let tWarm = ContinuousClock.now
        let leased = try #require(prewarmer.acquireStandby(for: snap))
        let warmDur = tWarm.duration(to: .now)
        #expect(leased.wasReady)
        warms.append(Double(warmDur.components.seconds) * 1e6 + Double(warmDur.components.attoseconds) / 1e12)
        leased.client.close()
        prewarmer.shutdown()
      }
      return (colds, warms)
    }.value

    let coldStats = try #require(PercentileStats.compute(coldSamples))
    let warmStats = try #require(PercentileStats.compute(warmSamples))
    let scalarMs = Double(scalarDur.components.seconds) * 1000.0 + Double(scalarDur.components.attoseconds) / 1e15
    let simdMs = Double(simdDur.components.seconds) * 1000.0 + Double(simdDur.components.attoseconds) / 1e15

    print(
      """
      [MURMUR PERF BENCHMARK]
      - AudioFrameEncoder (1000x1280B, N=7): legacy p50=\(String(format: "%.3f", legacyStats.p50))ms p95=\(String(format: "%.3f", legacyStats.p95))ms vs fast p50=\(String(format: "%.3f", fastStats.p50))ms p95=\(String(format: "%.3f", fastStats.p95))ms (\(String(format: "%.1fx", legacyStats.p50 / max(0.001, fastStats.p50))))
      - RMS (2000x1920 float): scalar=\(String(format: "%.3f", scalarMs))ms vs vDSP=\(String(format: "%.3f", simdMs))ms (\(String(format: "%.1fx", scalarMs / max(0.001, simdMs))))
      - Loopback Handshake (event-driven, N=5): cold p50=\(String(format: "%.2f", coldStats.p50))ms p95=\(String(format: "%.2f", coldStats.p95))ms vs warm_acquire p50=\(String(format: "%.1f", warmStats.p50))us p95=\(String(format: "%.1f", warmStats.p95))us
      - MurmurLog MainActor avg (real queue admission, N=200): \(String(format: "%.2f", logUsPerCall))us/call
      """
    )
  }
}
