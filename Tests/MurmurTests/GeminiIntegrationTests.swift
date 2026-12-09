import AppKit
import XCTest

@testable import Murmur

final class GeminiIntegrationTests: XCTestCase {
  @MainActor
  func testLiveSpeechToClipboard() async throws {
    guard let path = ProcessInfo.processInfo.environment["MURMUR_GEMINI_FIXTURE"] else {
      throw XCTSkip("需要显式提供测试语音才能调用真实 Gemini API")
    }
    let samples = try Data(contentsOf: URL(fileURLWithPath: path))
    guard samples.count > 0, samples.count <= 32_000 * 8, samples.count.isMultiple(of: 2) else {
      throw MurmurError("测试语音必须为 8 秒以内的 PCM16 单声道音频")
    }
    let key = KeychainStore.readKey()
    guard !key.isEmpty else { throw MurmurError("未配置 Gemini 密钥") }
    let name = UUID().uuidString
    let board = NSPasteboard.withUniqueName()
    let defaults = try XCTUnwrap(UserDefaults(suiteName: name))
    let state = Coordinator(defaults: defaults, clipboard: ClipboardVault(board: board))
    state.soundEnabled = false
    defer {
      state.cancel()
      board.releaseGlobally()
      defaults.removePersistentDomain(forName: name)
    }
    state.phase = .listening
    let client = GeminiClient(mode: .verbatim)
    state.attach(client)
    Task { await client.run(key: key) }
    for _ in 0..<200 where !client.ready && !client.closed {
      try await Task.sleep(for: .milliseconds(50))
    }
    guard client.ready else { throw MurmurError("Gemini 握手失败：" + state.message) }
    for offset in stride(from: 0, to: samples.count, by: 1600) {
      let frame = samples.subdata(in: offset..<min(offset + 1600, samples.count))
      client.appendAudio(frame)
      if frame.withUnsafeBytes({ bytes in
        bytes.bindMemory(to: Int16.self).contains { abs(Int($0)) > 500 }
      }) {
        state.lastVoice = Date()
      }
      try await Task.sleep(for: .milliseconds(50))
    }
    state.finish()
    for _ in 0..<60 where state.phase == .finalizing {
      try await Task.sleep(for: .milliseconds(50))
    }
    let text = try XCTUnwrap(board.string(forType: .string), state.message)
    XCTAssertTrue(text.contains("先别上线") && text.contains("等我确认"), text)
    XCTAssertEqual(state.drafts.first?.text, text)
    XCTAssertEqual(state.drafts.first?.destination, .clipboard)
  }
}
