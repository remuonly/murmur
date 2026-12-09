import Foundation

enum TranscriptionMode: String, Codable, CaseIterable, Sendable {
  case verbatim = "VERBATIM"
  case smart = "SMART"

  var isSmart: Bool { self == .smart }
}

enum DeliveryDestination: String, Codable, Sendable {
  case cursor = "已输入"
  case clipboard = "已拷贝"
  case saved = "已留存"
  case review = "待核对"

  var symbolName: String {
    switch self {
    case .cursor: "text.cursor"
    case .clipboard: "doc.on.clipboard"
    case .saved: "tray.and.arrow.down"
    case .review: "exclamationmark.circle"
    }
  }

  var isReview: Bool { self == .review }
}

enum NoticeKind: Equatable, Sendable {
  case missingKey
  case missingMic
  case missingAccessibility
}

enum DictationPhase: Equatable, Sendable {
  case idle
  case listening
  case finalizing
  case delivering
  case success
  case review
  case notice(NoticeKind)

  var isActiveSession: Bool {
    switch self {
    case .listening, .finalizing: true
    default: false
    }
  }
}

struct Draft: Identifiable, Codable, Equatable, Sendable {
  var id: UUID
  var date: Date
  var text: String
  var destination: DeliveryDestination
  var mode: TranscriptionMode

  var isReview: Bool { destination.isReview }

  init(
    id: UUID = UUID(),
    date: Date = Date(),
    text: String,
    destination: DeliveryDestination,
    mode: TranscriptionMode
  ) {
    self.id = id
    self.date = date
    self.text = text
    self.destination = destination
    self.mode = mode
  }

  // Backward-compatible decoding with V1 drafts stored in UserDefaults.
  private enum CodingKeys: String, CodingKey {
    case id, date, text, destination, mode
  }
  private enum LegacyKeys: String, CodingKey { case createdAt }

  init(from decoder: Decoder) throws {
    let container = try decoder.container(keyedBy: CodingKeys.self)
    id = try container.decodeIfPresent(UUID.self, forKey: .id) ?? UUID()
    let legacy = try decoder.container(keyedBy: LegacyKeys.self)
    date =
      try container.decodeIfPresent(Date.self, forKey: .date)
      ?? legacy.decodeIfPresent(Date.self, forKey: .createdAt) ?? Date()
    text = try container.decode(String.self, forKey: .text)
    let rawDestination = try container.decode(String.self, forKey: .destination)
    destination = DeliveryDestination(rawValue: rawDestination) ?? .clipboard
    let rawMode = try container.decodeIfPresent(String.self, forKey: .mode) ?? "VERBATIM"
    mode = TranscriptionMode(rawValue: rawMode) ?? .verbatim
  }
}

struct MurmurError: LocalizedError, Sendable {
  let errorDescription: String?
  init(_ message: String) { self.errorDescription = message }
}
