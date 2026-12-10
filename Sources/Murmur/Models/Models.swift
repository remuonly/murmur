import Foundation

enum TranscriberProvider: String, Codable, CaseIterable, Sendable {
  case gemini
  case openai

  var displayName: String {
    switch self {
    case .gemini: "Google"
    case .openai: "OpenAI"
    }
  }

  var defaultModel: String {
    switch self {
    case .gemini: "gemini-3.5-transcribe-live"
    case .openai: "gpt-live-transcribe"
    }
  }

  var sampleRate: Double {
    switch self {
    case .gemini: 16_000
    case .openai: 24_000
    }
  }

  var defaultEnvVar: String {
    switch self {
    case .gemini: "GEMINI_API_KEY"
    case .openai: "OPENAI_API_KEY"
    }
  }
}

enum DeliveryDestination: String, Codable, Sendable {
  case cursor = "已输入"
  case clipboard = "已拷贝"
  case saved = "已留存"
}

enum NoticeSignal: Equatable, Sendable {
  case missingKey(TranscriberProvider)
  case missingMic
  case configError(String)
  case error(String)

  /// Distinguishes setup/configuration attention (`!`) from genuine runtime/API failure (`×`).
  var isSetupRequired: Bool {
    switch self {
    case .missingKey, .missingMic, .configError: true
    case .error: false
    }
  }

  /// Human-readable status string shown only in the read-only menu bar & log file (never in HUD).
  var statusText: String {
    switch self {
    case .missingKey(let provider):
      "未配置 \(provider.displayName) API Key（请编辑 config.json）"
    case .missingMic:
      "需授予麦克风权限"
    case .configError(let detail):
      "配置解析失败：\(detail)"
    case .error(let message):
      message
    }
  }
}

enum DictationPhase: Equatable, Sendable {
  case idle
  case listening
  case finalizing
  case delivering
  case feedback(DeliveryDestination)
  case empty
  case notice(NoticeSignal)

  var isActiveSession: Bool {
    switch self {
    case .listening, .finalizing: true
    default: false
    }
  }
}

struct LastTranscript: Codable, Equatable, Sendable {
  let date: Date
  let text: String
  let destination: DeliveryDestination
  let provider: TranscriberProvider

  init(
    date: Date = Date(),
    text: String,
    destination: DeliveryDestination,
    provider: TranscriberProvider
  ) {
    self.date = date
    self.text = text
    self.destination = destination
    self.provider = provider
  }
}

struct MurmurError: LocalizedError, Sendable {
  let errorDescription: String?
  init(_ message: String) { self.errorDescription = message }
}
