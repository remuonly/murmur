import Foundation

/// $O(1)$ amortized ring deque that clears popped slots immediately so `Data` buffers are released
/// as soon as they are dequeued.
struct RingDeque<Element>: Sendable where Element: Sendable {
  private var storage: [Element?]
  private var head: Int = 0
  private(set) var count: Int = 0

  init(initialCapacity: Int = 16) {
    let cap = max(4, initialCapacity)
    storage = Array(repeating: nil, count: cap)
  }

  var isEmpty: Bool { count == 0 }

  mutating func append(_ element: Element) {
    if count == storage.count {
      grow()
    }
    let tail = (head + count) % storage.count
    storage[tail] = element
    count += 1
  }

  mutating func popFirst() -> Element? {
    guard count > 0 else { return nil }
    let element = storage[head]
    storage[head] = nil
    head = (head + 1) % storage.count
    count -= 1
    if count == 0 {
      head = 0
    }
    return element
  }

  mutating func removeAll(keepingCapacity: Bool = false) {
    if keepingCapacity {
      for idx in 0..<count {
        storage[(head + idx) % storage.count] = nil
      }
      head = 0
      count = 0
    } else {
      storage = Array(repeating: nil, count: 16)
      head = 0
      count = 0
    }
  }

  mutating func drainAll() -> [Element] {
    guard count > 0 else { return [] }
    var out: [Element] = []
    out.reserveCapacity(count)
    while let next = popFirst() {
      out.append(next)
    }
    return out
  }

  private mutating func grow() {
    let newCapacity = storage.count * 2
    var next: [Element?] = Array(repeating: nil, count: newCapacity)
    for i in 0..<count {
      next[i] = storage[(head + i) % storage.count]
    }
    storage = next
    head = 0
  }
}

/// Zero-`JSONSerialization` UTF-8 template encoder for high-frequency realtime PCM audio frames.
/// Base64 output (`[A-Za-z0-9+/=]`) never requires JSON string escaping, avoiding Swift->Obj-C
/// dictionary bridging, `JSONSerialization`, and superfluous `\/` escaping.
enum AudioFrameEncoder {
  private static let geminiPrefix = Array(
    "{\"realtimeInput\":{\"audio\":{\"mimeType\":\"audio/pcm;rate=16000\",\"data\":\"".utf8)
  private static let geminiSuffix = Array("\"}}}" .utf8)

  private static let openAIPrefix = Array("{\"type\":\"input_audio_buffer.append\",\"audio\":\"".utf8)
  private static let openAISuffix = Array("\"}".utf8)

  static let geminiAudioStreamEnd = "{\"realtimeInput\":{\"audioStreamEnd\":true}}"
  static let openAICommit = "{\"type\":\"input_audio_buffer.commit\"}"

  static func encodeGeminiAudio(_ pcm: Data) -> String {
    encodeWithTemplate(pcm, prefix: geminiPrefix, suffix: geminiSuffix)
  }

  static func encodeOpenAIAudio(_ pcm: Data) -> String {
    encodeWithTemplate(pcm, prefix: openAIPrefix, suffix: openAISuffix)
  }

  private static func encodeWithTemplate(
    _ pcm: Data, prefix: [UInt8], suffix: [UInt8]
  ) -> String {
    let b64 = pcm.base64EncodedData()
    var buffer = Data(capacity: prefix.count + b64.count + suffix.count)
    buffer.append(contentsOf: prefix)
    buffer.append(b64)
    buffer.append(contentsOf: suffix)
    return String(decoding: buffer, as: UTF8.self)
  }
}
