import AppKit
import Foundation
import Network
import Testing
import os

@testable import Murmur

private final class LoopbackWebSocketPeer: @unchecked Sendable {
  let listener: NWListener
  let queue = DispatchQueue(label: "murmur.tests.websocket")
  var connection: NWConnection?
  let handler: @Sendable (JSONObject) -> [JSONObject]

  init(handler: @escaping @Sendable (JSONObject) -> [JSONObject]) throws {
    self.handler = handler
    let ws = NWProtocolWebSocket.Options()
    ws.autoReplyPing = true
    let params = NWParameters.tcp
    params.requiredLocalEndpoint = .hostPort(host: "127.0.0.1", port: .any)
    params.defaultProtocolStack.applicationProtocols.insert(ws, at: 0)
    listener = try NWListener(using: params)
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
        self.connection = conn
        conn.start(queue: self.queue)
        self.readLoop(conn)
      }
      listener.start(queue: queue)
    }
  }

  private func readLoop(_ conn: NWConnection) {
    conn.receiveMessage { [weak self] data, _, _, error in
      guard let self, error == nil, let data,
        let obj = (try? JSONSerialization.jsonObject(with: data)) as? JSONObject
      else { return }
      for reply in self.handler(obj) {
        let bytes = try! JSONSerialization.data(withJSONObject: reply)
        let ctx = NWConnection.ContentContext(
          identifier: "text", metadata: [NWProtocolWebSocket.Metadata(opcode: .text)])
        conn.send(content: bytes, contentContext: ctx, isComplete: true, completion: .idempotent)
      }
      self.readLoop(conn)
    }
  }

  func stop() {
    queue.async {
      self.connection?.cancel()
      self.listener.cancel()
    }
  }
}

@Suite("Gemini & OpenAI Live Streaming Protocols (Route 1)")
@MainActor
struct StreamingTests {
  // MARK: - Google Gemini Live

  @Test("Gemini VERBATIM setup, 16kHz PCM stream, and instant generationComplete delivery")
  func geminiVerbatimStream() async throws {
    let peer = try LoopbackWebSocketPeer { obj in
      if let setup = obj["setup"] as? JSONObject {
        #expect(setup["model"] as? String == "models/gemini-transcribe-live-1")
        #expect(
          (setup["inputAudioTranscription"] as? JSONObject)?["mode"] as? String == "VERBATIM")
        // Dedicated transcribe-live model must NOT receive unsupported systemInstruction/maxOutputTokens.
        #expect(setup["systemInstruction"] == nil)
        #expect((setup["generationConfig"] as? JSONObject)?["maxOutputTokens"] == nil)
        return [["setupComplete": [:]]]
      }
      let input = obj["realtimeInput"] as? JSONObject
      if input?["audioStreamEnd"] as? Bool == true {
        return [
          ["serverContent": ["inputTranscription": ["text": "百分之五十"]]],
          ["serverContent": ["generationComplete": true]],
        ]
      }
      #expect((input?["audio"] as? JSONObject)?["mimeType"] as? String == "audio/pcm;rate=16000")
      return [
        ["serverContent": ["interimInputTranscription": ["text": "应被忽略的中间态"]]],
        ["serverContent": ["inputTranscription": ["text": "嗯，我改一下，"]]],
      ]
    }
    let url = try await peer.start()
    defer { peer.stop() }

    let name = UUID().uuidString
    let defaults = try #require(UserDefaults(suiteName: name))
    let board = NSPasteboard.withUniqueName()
    let (store, dir) = DeliveryTests.makeIsolatedConfigStore()
    defer {
      store.stopWatching()
      defaults.removePersistentDomain(forName: name)
      board.releaseGlobally()
      try? FileManager.default.removeItem(at: dir)
    }
    let engine = DictationEngine(
      configStore: store, defaults: defaults, clipboard: ClipboardVault(board: board))
    defer { engine.cancel() }

    let client = GeminiTranscriber { request in
      #expect(request.value(forHTTPHeaderField: "x-goog-api-key") == "gem-key")
      return URLSession.shared.webSocketTask(with: url)
    }
    engine.phase = .listening
    engine.attach(client)
    client.appendAudio(Data([1, 2]))
    let runTask = Task { await client.run(key: "gem-key") }
    engine.finish()

    for _ in 0..<60 where engine.phase == .finalizing {
      try await Task.sleep(for: .milliseconds(25))
    }
    // No editable focus: holds persistently in awaitingCopy without touching clipboard until clicked.
    #expect(engine.phase == .awaitingCopy)
    #expect(engine.pendingCopyText == "嗯，我改一下，百分之五十")
    #expect(board.string(forType: .string) == nil)
    #expect(defaults.object(forKey: "lastTranscript") == nil)

    engine.confirmPendingCopy()
    #expect(board.string(forType: .string) == "嗯，我改一下，百分之五十")
    #expect(engine.phase == .feedback(.clipboard))
    client.close()
    await runTask.value
  }

  @Test("Gemini resumeAudio preserves strict pre-roll frame and end-marker ordering")
  func geminiResumePreservesOrder() async throws {
    let peer = try LoopbackWebSocketPeer { obj in
      if obj["setup"] != nil { return [["setupComplete": [:]]] }
      let input = obj["realtimeInput"] as? JSONObject
      let payload = (input?["audio"] as? JSONObject)?["data"] as? String
      return [["serverContent": ["inputTranscription": ["text": (payload ?? "end") + "|"]]]]
    }
    let url = try await peer.start()
    defer { peer.stop() }

    let client = GeminiTranscriber { _ in URLSession.shared.webSocketTask(with: url) }
    defer { client.close() }

    var latest = ""
    var endCount = 0
    client.onEvent = { event in
      if case .transcript(let text) = event {
        latest = text
      }
    }
    client.onEndSent = {
      endCount += 1
      if endCount == 1 {
        client.resumeAudio()
        client.appendAudio(Data([3]))
        client.finish()
        client.finish()
      }
    }
    defer { client.onEndSent = {} }

    client.appendAudio(Data([1]))
    client.appendAudio(Data([2]))
    client.finish()

    let connection = Task { await client.run(key: "test") }
    let expected = "AQ==|Ag==|end|Aw==|end|"
    for _ in 0..<80 where latest != expected {
      try await Task.sleep(for: .milliseconds(25))
    }
    #expect(latest == expected)
    #expect(endCount == 2)
    client.close()
    await connection.value
  }

  @Test("Gemini 8s pre-roll overflow closes and reports exactly once")
  func geminiPreRollOverflow() {
    let client = GeminiTranscriber()
    var events: [TranscriberEvent] = []
    client.onEvent = { events.append($0) }
    client.appendAudio(Data(repeating: 0, count: 256_000))
    client.appendAudio(Data())
    #expect(events.isEmpty)
    client.appendAudio(Data([1, 2]))
    client.appendAudio(Data([3, 4]))
    #expect(client.closed)
    #expect(events.count == 1)
  }

  @Test("Non-transcribe Gemini Live models suppress conversational replies in setup")
  func geminiGeneralModelSuppressesReplies() async throws {
    let peer = try LoopbackWebSocketPeer { obj in
      if let setup = obj["setup"] as? JSONObject {
        #expect(setup["model"] as? String == "models/gemini-2.5-flash-live")
        #expect((setup["generationConfig"] as? JSONObject)?["maxOutputTokens"] as? Int == 1)
        #expect(setup["systemInstruction"] != nil)
        return [["setupComplete": [:]]]
      }
      if (obj["realtimeInput"] as? JSONObject)?["audioStreamEnd"] as? Bool == true {
        return [
          ["serverContent": ["inputTranscription": ["text": "无回复转写"]]],
          ["serverContent": ["turnComplete": true]],
        ]
      }
      return []
    }
    let url = try await peer.start()
    defer { peer.stop() }

    let client = GeminiTranscriber(model: "gemini-2.5-flash-live") { _ in
      URLSession.shared.webSocketTask(with: url)
    }
    defer { client.close() }
    var latest = ""
    var completed = false
    client.onEvent = { event in
      switch event {
      case .transcript(let text): latest = text
      case .completed: completed = true
      default: break
      }
    }
    client.appendAudio(Data([1, 2]))
    client.finish()
    let task = Task { await client.run(key: "test") }
    for _ in 0..<80 where !completed {
      try await Task.sleep(for: .milliseconds(25))
    }
    #expect(completed)
    #expect(latest == "无回复转写")
    client.close()
    await task.value
  }

  @Test("Gemini finalizing resume and long hands-free silence rotate to fresh zero-history sockets")
  func geminiContextIsolationOnResumeAndHandsFreeRotation() {
    DeliveryTests.withIsolatedEngine { engine in
      // 1. Resuming during `.finalizing` for Gemini tears down the old socket & preserves prefix locally
      let first = GeminiTranscriber()
      engine.attach(first)
      engine.phase = .finalizing
      engine.transcript = "第一段已确认"

      let reused = engine.prepareTranscript(resume: true)
      #expect(reused == nil)
      #expect(first.closed)
      #expect(engine.prefix == "第一段已确认")
      #expect(engine.transcript == "第一段已确认")

      // 2. Long hands-free Gemini session rotates cleanly at a silence boundary
      let longSession = GeminiTranscriber()
      engine.attach(longSession)
      engine.phase = .listening
      engine.handsFree = true
      let t0 = Date(timeIntervalSince1970: 1_000)
      engine.sessionStartedAt = t0
      engine.transcript = "第一分钟内容"
      engine.lastVoice = t0.addingTimeInterval(55.5)
      engine.lastConfirmation = t0.addingTimeInterval(54.0)

      // Mid-speech (< 1.6s silence & unconfirmed tail): must NOT rotate yet
      #expect(
        engine.rotateGeminiSessionIfNeeded(now: t0.addingTimeInterval(56.0)) { GeminiTranscriber() }
          == false)
      #expect(!longSession.closed)

      // Natural silence gap >= 1.6s after >= 55s: rotates to fresh socket and saves prefix
      var createdFresh: GeminiTranscriber?
      let rotated = engine.rotateGeminiSessionIfNeeded(now: t0.addingTimeInterval(58.0)) {
        let next = GeminiTranscriber()
        createdFresh = next
        return next
      }
      #expect(rotated == true)
      #expect(longSession.closed)
      #expect(engine.session === createdFresh)
      #expect(engine.prefix == "第一分钟内容")
      #expect(engine.sessionStartedAt == t0.addingTimeInterval(58.0))
    }
  }

  // MARK: - OpenAI Realtime Transcription

  @Test("OpenAI 24kHz Realtime protocol deduplicates delta + completed transcripts")
  func openAIRealtimeProtocol() async throws {
    let peer = try LoopbackWebSocketPeer { obj in
      guard let type = obj["type"] as? String else { return [] }
      switch type {
      case "session.update":
        let session = obj["session"] as? JSONObject
        #expect(session?["type"] as? String == "transcription")
        let audioIn = (session?["audio"] as? JSONObject)?["input"] as? JSONObject
        #expect((audioIn?["format"] as? JSONObject)?["rate"] as? Int == 24_000)
        #expect(
          (audioIn?["transcription"] as? JSONObject)?["model"] as? String == "gpt-live-transcribe")
        #expect(audioIn?["turn_detection"] is NSNull)
        return [["type": "session.updated"]]

      case "input_audio_buffer.append":
        #expect(obj["audio"] as? String != nil)
        return [
          [
            "type": "conversation.item.input_audio_transcription.delta",
            "item_id": "item_1",
            "delta": "嗯，先别动",
          ]
        ]

      case "input_audio_buffer.commit":
        return [
          [
            "type": "conversation.item.input_audio_transcription.delta",
            "item_id": "item_1",
            "delta": "生产环境",
          ],
          [
            "type": "conversation.item.input_audio_transcription.completed",
            "item_id": "item_1",
            "transcript": "嗯，先别动生产环境",
          ],
        ]

      default:
        return []
      }
    }
    let url = try await peer.start()
    defer { peer.stop() }

    let name = UUID().uuidString
    let defaults = try #require(UserDefaults(suiteName: name))
    let board = NSPasteboard.withUniqueName()
    let openaiConfig = MurmurConfig(
      provider: .openai,
      openai: ProviderSettings(apiKey: "sk-test", model: "gpt-live-transcribe", baseURL: ""),
      audio: AudioSettings(inputDevice: "default", soundEffects: false)
    )
    let (store, dir) = DeliveryTests.makeIsolatedConfigStore(config: openaiConfig)
    defer {
      store.stopWatching()
      defaults.removePersistentDomain(forName: name)
      board.releaseGlobally()
      try? FileManager.default.removeItem(at: dir)
    }
    let engine = DictationEngine(
      configStore: store, defaults: defaults, clipboard: ClipboardVault(board: board))
    defer { engine.cancel() }

    let client = OpenAITranscriber(model: "gpt-live-transcribe") { request in
      #expect(request.value(forHTTPHeaderField: "Authorization") == "Bearer sk-test")
      return URLSession.shared.webSocketTask(with: url)
    }
    engine.phase = .listening
    engine.attach(client)
    client.appendAudio(Data([10, 20, 30, 40]))
    let runTask = Task { await client.run(key: "sk-test") }
    engine.finish()

    for _ in 0..<60 where engine.phase == .finalizing {
      try await Task.sleep(for: .milliseconds(25))
    }
    #expect(engine.phase == .awaitingCopy)
    #expect(engine.pendingCopyText == "嗯，先别动生产环境")
    #expect(board.string(forType: .string) == nil)

    engine.confirmPendingCopy()
    #expect(board.string(forType: .string) == "嗯，先别动生产环境")
    #expect(engine.phase == .feedback(.clipboard))
    client.close()
    await runTask.value
  }

  @Test("OpenAI multiple transcription items concatenate in arrival order")
  func openAIMultipleItemsOrder() async throws {
    let peer = try LoopbackWebSocketPeer { obj in
      guard let type = obj["type"] as? String else { return [] }
      if type == "session.update" { return [["type": "session.updated"]] }
      if type == "input_audio_buffer.commit" {
        return [
          [
            "type": "conversation.item.input_audio_transcription.completed",
            "item_id": "item_1",
            "transcript": "第一句，",
          ],
          [
            "type": "conversation.item.input_audio_transcription.completed",
            "item_id": "item_2",
            "transcript": "第二句。",
          ],
        ]
      }
      return []
    }
    let url = try await peer.start()
    defer { peer.stop() }

    let client = OpenAITranscriber { _ in URLSession.shared.webSocketTask(with: url) }
    defer { client.close() }
    var latest = ""
    client.onEvent = { event in
      if case .transcript(let text) = event { latest = text }
    }
    client.appendAudio(Data([1, 2]))
    client.finish()
    let task = Task { await client.run(key: "sk-test") }
    for _ in 0..<80 where latest != "第一句，第二句。" {
      try await Task.sleep(for: .milliseconds(25))
    }
    #expect(latest == "第一句，第二句。")
    client.close()
    await task.value
  }

  @Test("OpenAI empty audio cycle skips wire commit so server never rejects empty buffer")
  func openAIEmptyCycleSkipsWireCommit() async throws {
    let receivedCommit = OSAllocatedUnfairLock<Bool>(initialState: false)
    let peer = try LoopbackWebSocketPeer { obj in
      guard let type = obj["type"] as? String else { return [] }
      if type == "session.update" { return [["type": "session.updated"]] }
      if type == "input_audio_buffer.commit" {
        receivedCommit.withLock { $0 = true }
        return [
          [
            "type": "error",
            "error": [
              "code": "input_audio_buffer_commit_empty",
              "message": "Error committing input audio buffer: buffer too small",
            ],
          ]
        ]
      }
      return []
    }
    let url = try await peer.start()
    defer { peer.stop() }

    let client = OpenAITranscriber { _ in URLSession.shared.webSocketTask(with: url) }
    defer { client.close() }
    var endSentCount = 0
    var errorCount = 0
    client.onEndSent = { endSentCount += 1 }
    client.onEvent = { event in
      if case .error = event { errorCount += 1 }
    }
    client.finish(sealID: 42)
    let task = Task { await client.run(key: "sk-test") }
    for _ in 0..<80 where endSentCount == 0 {
      try await Task.sleep(for: .milliseconds(20))
    }
    #expect(endSentCount == 1)
    #expect(!receivedCommit.withLock { $0 })
    #expect(errorCount == 0)
    #expect(client.hasWireSentEOS(forSealID: 42))
    client.close()
    await task.value
  }

  @Test("OpenAI 8s 24kHz pre-roll buffer limit is 384KB")
  func openAIPreRollOverflow() {
    let client = OpenAITranscriber()
    var events: [TranscriberEvent] = []
    client.onEvent = { events.append($0) }
    client.appendAudio(Data(repeating: 0, count: 384_000))
    #expect(events.isEmpty)
    client.appendAudio(Data([1, 2]))
    #expect(client.closed)
    #expect(events.count == 1)
  }
}
