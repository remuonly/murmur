import Foundation

@MainActor
final class OpenAITranscriber: LiveTranscriber {
  nonisolated static let defaultEndpoint = "wss://api.openai.com/v1/realtime?intent=transcription"

  let provider: TranscriberProvider = .openai
  let sampleRate: Double = TranscriberProvider.openai.sampleRate
  let model: String
  let endpoint: URL

  private let transport: WebSocketTransport
  private var socket: URLSessionWebSocketTask?
  private var queue: [Data] = []
  private var queuedBytes = 0
  private var sending = false
  private var audioCycle = 0

  /// Tracks ordered transcription items so delta chunks and final `completed` transcripts
  /// never duplicate across single or resumed commits.
  private var itemOrder: [String] = []
  private var itemTexts: [String: String] = [:]

  private(set) var ready = false
  private(set) var ending = false
  private(set) var endSent = false
  private(set) var closed = false

  var onEndSent: () -> Void = {}
  var onEvent: (TranscriberEvent) -> Void = { _ in }

  init(
    model: String = TranscriberProvider.openai.defaultModel,
    endpoint: URL = URL(string: OpenAITranscriber.defaultEndpoint)!,
    transport: @escaping WebSocketTransport = { URLSession.shared.webSocketTask(with: $0) }
  ) {
    self.model = model
    self.endpoint = endpoint
    self.transport = transport
  }

  private func makeSocket(key: String) -> URLSessionWebSocketTask {
    var request = URLRequest(url: endpoint)
    request.setValue("Bearer \(key)", forHTTPHeaderField: "Authorization")
    return transport(request)
  }

  private func sendJSON(_ object: JSONObject) async throws {
    guard let socket else { throw MurmurError("转写连接尚未建立") }
    let data = try JSONSerialization.data(withJSONObject: object)
    try await socket.send(.string(String(decoding: data, as: UTF8.self)))
  }

  func run(key: String) async {
    guard !closed, socket == nil else { return }
    let task = makeSocket(key: key)
    socket = task
    task.resume()

    do {
      try await sendJSON([
        "type": "session.update",
        "session": [
          "type": "transcription",
          "audio": [
            "input": [
              "format": ["type": "audio/pcm", "rate": Int(sampleRate)],
              "transcription": ["model": model],
              "turn_detection": NSNull(),
            ]
          ],
        ],
      ])

      while !closed {
        let message = try await task.receive()
        let data: Data
        switch message {
        case .data(let d): data = d
        case .string(let s): data = Data(s.utf8)
        @unknown default: continue
        }
        guard !closed, let obj = try JSONSerialization.jsonObject(with: data) as? JSONObject,
          let eventType = obj["type"] as? String
        else { continue }

        switch eventType {
        case "session.updated":
          ready = true
          onEvent(.ready)
          pump()

        case "conversation.item.input_audio_transcription.delta":
          // Accumulate silently in memory so partial speech is never lost on mid-stream disconnect.
          if let delta = obj["delta"] as? String, !delta.isEmpty {
            let itemID = (obj["item_id"] as? String) ?? "__default__"
            if itemTexts[itemID] == nil { itemOrder.append(itemID) }
            itemTexts[itemID, default: ""] += delta
            onEvent(.transcript(joinedTranscript()))
          }

        case "conversation.item.input_audio_transcription.completed":
          let itemID = (obj["item_id"] as? String) ?? "__default__"
          if let transcript = obj["transcript"] as? String {
            if itemTexts[itemID] == nil { itemOrder.append(itemID) }
            itemTexts[itemID] = transcript
            let combined = joinedTranscript()
            if !combined.isEmpty { onEvent(.transcript(combined)) }
          }
          if endSent {
            onEvent(.completed)
          }

        case "conversation.item.input_audio_transcription.failed":
          let detail = (obj["error"] as? JSONObject)?["message"] as? String ?? "OpenAI 转写失败"
          throw MurmurError(detail)

        case "error":
          let detail = (obj["error"] as? JSONObject)?["message"] as? String ?? "OpenAI 返回错误"
          throw MurmurError(detail)

        default:
          break
        }
      }
    } catch {
      if !closed {
        close()
        onEvent(.error(error.localizedDescription))
      }
    }
  }

  private func joinedTranscript() -> String {
    itemOrder.compactMap { itemTexts[$0] }.joined()
  }

  func appendAudio(_ data: Data) {
    guard !ending, !closed, !data.isEmpty else { return }
    // Up to 8s of 24kHz Int16 mono pre-roll buffer (384 KB).
    let maxBytes = Int(sampleRate) * 2 * 8
    if data.count > maxBytes - queuedBytes {
      close()
      onEvent(.error("网络未能及时接收音频"))
      return
    }
    queue.append(data)
    queuedBytes += data.count
    pump()
  }

  func finish() {
    guard !ending, !closed else { return }
    ending = true
    pump()
  }

  func resumeAudio() {
    guard !closed else { return }
    audioCycle += 1
    ending = false
    endSent = false
  }

  private func pump() {
    guard ready, !sending, !closed else { return }
    sending = true
    Task { @MainActor [weak self] in
      guard let self else { return }
      defer { self.sending = false }
      do {
        while !self.closed {
          if self.queue.isEmpty {
            guard self.ending && !self.endSent else { break }
            let cycle = self.audioCycle
            try await self.sendJSON(["type": "input_audio_buffer.commit"])
            if !self.closed && cycle == self.audioCycle {
              self.endSent = true
              self.onEndSent()
            }
            continue
          }
          let chunk = self.queue.removeFirst()
          let encoded = chunk.base64EncodedString()
          try await self.sendJSON([
            "type": "input_audio_buffer.append",
            "audio": encoded,
          ])
          if !self.closed { self.queuedBytes -= chunk.count }
        }
      } catch {
        if !self.closed {
          self.close()
          self.onEvent(.error(error.localizedDescription))
        }
      }
    }
  }

  func close() {
    closed = true
    queue.removeAll()
    queuedBytes = 0
    socket?.cancel(with: .goingAway, reason: nil)
    socket = nil
  }
}
