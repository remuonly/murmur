import Foundation

typealias JSONObject = [String: Any]

enum GeminiEvent: Sendable, Equatable {
  case ready
  case interim(String)
  case finalAppend(String)
  case finalReplace(String)
  case turnComplete
  case error(String)
}

@MainActor
final class GeminiClient {
  nonisolated static let model = "gemini-3.5-transcribe-live"
  nonisolated static let sampleRate: Double = 16_000
  nonisolated static let endpoint =
    "wss://generativelanguage.googleapis.com/ws/google.ai.generativelanguage.v1beta.GenerativeService.BidiGenerateContent"

  private var socket: URLSessionWebSocketTask?
  private let transport: @Sendable (URLRequest) -> URLSessionWebSocketTask
  let mode: TranscriptionMode

  private(set) var ready = false
  private(set) var ending = false
  private(set) var endSent = false
  private(set) var closed = false
  private var queue: [Data] = []
  private var queuedBytes = 0
  private var sending = false
  private var audioCycle = 0

  var onEndSent: () -> Void = {}
  var onEvent: (GeminiEvent) -> Void = { _ in }

  init(
    mode: TranscriptionMode,
    transport: @escaping @Sendable (URLRequest) -> URLSessionWebSocketTask = {
      URLSession.shared.webSocketTask(with: $0)
    }
  ) {
    self.mode = mode
    self.transport = transport
  }

  private func makeSocket(key: String) -> URLSessionWebSocketTask {
    var request = URLRequest(url: URL(string: Self.endpoint)!)
    request.setValue(key, forHTTPHeaderField: "x-goog-api-key")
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
        "setup": [
          "model": "models/" + Self.model,
          "generationConfig": ["responseModalities": ["TEXT"]],
          "inputAudioTranscription": ["mode": mode.rawValue],
        ]
      ])

      while !closed {
        let message = try await task.receive()
        let data: Data
        switch message {
        case .data(let d): data = d
        case .string(let s): data = Data(s.utf8)
        @unknown default: continue
        }
        guard !closed, let obj = try JSONSerialization.jsonObject(with: data) as? JSONObject else {
          continue
        }
        if let error = obj["error"] as? JSONObject {
          throw MurmurError(error["message"] as? String ?? "服务端返回错误")
        }
        if obj["setupComplete"] != nil {
          ready = true
          onEvent(.ready)
          pump()
        }
        if let body = obj["serverContent"] as? JSONObject {
          if let final = body["inputTranscription"] as? JSONObject,
            let text = final["text"] as? String
          {
            if mode.isSmart {
              onEvent(.finalReplace(text))
            } else {
              onEvent(.finalAppend(text))
            }
          }
          if let interim = body["interimInputTranscription"] as? JSONObject {
            onEvent(.interim(interim["text"] as? String ?? ""))
          }
          if body["turnComplete"] as? Bool == true && endSent {
            onEvent(.turnComplete)
          }
        }
      }
    } catch {
      if !closed {
        close()
        onEvent(.error(error.localizedDescription))
      }
    }
  }

  func appendAudio(_ data: Data) {
    guard !ending, !closed, !data.isEmpty else { return }
    // Allow up to ~8 seconds of pre-roll buffer (16kHz * 2 bytes * 8s = 256 KB)
    let maxBytes = Int(Self.sampleRate) * 2 * 8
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
            try await self.sendJSON(["realtimeInput": ["audioStreamEnd": true]])
            if !self.closed && cycle == self.audioCycle {
              self.endSent = true
              self.onEndSent()
            }
            continue
          }
          let chunk = self.queue.removeFirst()
          let encoded = chunk.base64EncodedString()
          try await self.sendJSON([
            "realtimeInput": [
              "audio": ["mimeType": "audio/pcm;rate=16000", "data": encoded]
            ]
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

  /// Performs a live WebSocket handshake against Gemini Live to validate the API key and measure RTT.
  static func verifyAPIKey(
    _ key: String,
    transport: @escaping @Sendable (URLRequest) -> URLSessionWebSocketTask = {
      URLSession.shared.webSocketTask(with: $0)
    }
  ) async -> Result<Int, MurmurError> {
    let trimmed = key.trimmingCharacters(in: .whitespacesAndNewlines)
    guard !trimmed.isEmpty else { return .failure(MurmurError("API Key 不能为空")) }
    guard !Task.isCancelled else { return .failure(MurmurError("验证已取消")) }

    let start = ContinuousClock.now
    let client = GeminiClient(mode: .verbatim, transport: transport)

    let (events, continuation) = AsyncStream<GeminiEvent>.makeStream()
    client.onEvent = { continuation.yield($0) }
    let connection = Task { await client.run(key: trimmed) }
    let timeout = Task {
      try await Task.sleep(for: .seconds(8))
      continuation.yield(.error("连接超时"))
    }
    defer {
      timeout.cancel()
      connection.cancel()
      client.close()
      continuation.finish()
    }
    for await event in events {
      guard !Task.isCancelled else { break }
      switch event {
      case .ready:
        let elapsed = start.duration(to: .now)
        let ms = Int(
          elapsed.components.seconds * 1000 + elapsed.components.attoseconds / 1_000_000_000_000_000
        )
        return .success(max(1, ms))
      case .error(let msg):
        return .failure(MurmurError(msg))
      default:
        break
      }
    }
    return .failure(MurmurError("验证已取消"))
  }
}
