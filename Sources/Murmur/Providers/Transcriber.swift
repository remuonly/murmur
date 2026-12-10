import Foundation

typealias JSONObject = [String: Any]
typealias WebSocketTransport = @Sendable (URLRequest) -> URLSessionWebSocketTask

enum TranscriberEvent: Sendable, Equatable {
  case ready
  /// Full verbatim transcript accumulated by this live session so far (never rendered in the HUD).
  case transcript(String)
  /// Server confirmed the tail of the audio stream has converged.
  case completed
  case error(String)
}

@MainActor
protocol LiveTranscriber: AnyObject, Sendable {
  var provider: TranscriberProvider { get }
  var sampleRate: Double { get }
  var ready: Bool { get }
  var ending: Bool { get }
  var endSent: Bool { get }
  var closed: Bool { get }
  var onEndSent: () -> Void { get set }
  var onEvent: (TranscriberEvent) -> Void { get set }

  func run(key: String) async
  func appendAudio(_ data: Data)
  func finish()
  func resumeAudio()
  func close()
}

enum TranscriberFactory {
  @MainActor
  static func make(
    provider: TranscriberProvider,
    model: String,
    endpoint: URL? = nil,
    transport: @escaping WebSocketTransport = { URLSession.shared.webSocketTask(with: $0) }
  ) -> any LiveTranscriber {
    let trimmed = model.trimmingCharacters(in: .whitespacesAndNewlines)
    let resolved = trimmed.isEmpty ? provider.defaultModel : trimmed
    let resolvedEndpoint = endpoint ?? EndpointResolver.defaultEndpoint(for: provider)
    switch provider {
    case .gemini:
      return GeminiTranscriber(model: resolved, endpoint: resolvedEndpoint, transport: transport)
    case .openai:
      return OpenAITranscriber(model: resolved, endpoint: resolvedEndpoint, transport: transport)
    }
  }
}
