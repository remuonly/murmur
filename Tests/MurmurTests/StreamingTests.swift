import AppKit
import Foundation
import Network
import Testing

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

  @Test("Gemini VERBATIM setup, 16kHz PCM stream, and instant turnComplete delivery")
  func geminiVerbatimStream() async throws {
    let peer = try LoopbackWebSocketPeer { obj in
      if let setup = obj["setup"] as? JSONObject {
        #expect(setup["model"] as? String == "models/gemini-3.5-transcribe-live")
        #expect(
          (setup["inputAudioTranscription"] as? JSONObject)?["mode"] as? String == "VERBATIM")
        return [["setupComplete": [:]]]
      }
      let input = obj["realtimeInput"] as? JSONObject
      if input?["audioStreamEnd"] as? Bool == true {
        return [
          ["serverContent": ["inputTranscription": ["text": "百分之五十"]]],
          ["serverContent": ["turnComplete": true]],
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
    #expect(board.string(forType: .string) == "嗯，我改一下，百分之五十")
    #expect(engine.lastTranscript?.text == "嗯，我改一下，百分之五十")
    #expect(engine.lastTranscript?.provider == .gemini)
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
    #expect(board.string(forType: .string) == "嗯，先别动生产环境")
    #expect(engine.lastTranscript?.provider == .openai)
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
