import Foundation

@MainActor
final class GeminiTranscriber: LiveTranscriber {
  nonisolated static let defaultEndpoint =
    "wss://generativelanguage.googleapis.com/ws/google.ai.generativelanguage.v1beta.GenerativeService.BidiGenerateContent"

  let provider: TranscriberProvider = .gemini
  let sampleRate: Double = TranscriberProvider.gemini.sampleRate
  let model: String
  let endpoint: URL

  private let transport: WebSocketTransport
  private var socket: URLSessionWebSocketTask?
  private var queue: [Data] = []
  private var queuedBytes = 0
  private var sending = false
  private var audioCycle = 0
  private var accumulated = ""

  private(set) var ready = false
  private(set) var ending = false
  private(set) var endSent = false
  private(set) var closed = false

  var onEndSent: () -> Void = {}
  var onEvent: (TranscriberEvent) -> Void = { _ in }

  init(
    model: String = TranscriberProvider.gemini.defaultModel,
    endpoint: URL = URL(string: GeminiTranscriber.defaultEndpoint)!,
    transport: @escaping WebSocketTransport = { URLSession.shared.webSocketTask(with: $0) }
  ) {
    self.model = model
    self.endpoint = endpoint
    self.transport = transport
  }

  private func makeSocket(key: String) -> URLSessionWebSocketTask {
    var request = URLRequest(url: endpoint)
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
      let modelResource = model.hasPrefix("models/") ? model : "models/" + model
      let isTranscribeModel = model.localizedCaseInsensitiveContains("transcribe")
      var generationConfig: JSONObject = ["responseModalities": ["TEXT"]]
      if !isTranscribeModel {
        // Non-transcribe Gemini Live models generate conversational replies into the session
        // context on every turn; cap output tokens to suppress multi-turn dialogue bloat.
        generationConfig["maxOutputTokens"] = 1
      }
      var setup: JSONObject = [
        "model": modelResource,
        "generationConfig": generationConfig,
        "inputAudioTranscription": ["mode": "VERBATIM"],
      ]
      if !isTranscribeModel {
        setup["systemInstruction"] = [
          "parts": [["text": "Transcribe only. Never reply or converse."]]
        ]
      }
      try await sendJSON(["setup": setup])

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
          throw MurmurError(error["message"] as? String ?? "Google 返回错误")
        }
        if obj["setupComplete"] != nil {
          ready = true
          onEvent(.ready)
          pump()
        }
        if let body = obj["serverContent"] as? JSONObject {
          // Only collect confirmed verbatim inputTranscription; ignore interim & modelTurn completely.
          if let final = body["inputTranscription"] as? JSONObject,
            let text = final["text"] as? String,
            !text.isEmpty
          {
            accumulated += text
            onEvent(.transcript(accumulated))
          }
          // `gemini-3.5-transcribe-live` signals end-of-segment via `generationComplete: true`
          // rather than `turnComplete: true`; honor both once `audioStreamEnd` has been flushed.
          let turnDone =
            (body["turnComplete"] as? Bool == true)
            || (body["generationComplete"] as? Bool == true)
          if turnDone && endSent {
            onEvent(.completed)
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
    // Up to 8s of 16kHz Int16 mono pre-roll buffer (256 KB).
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
}
