import AppKit
import Foundation
import Network
import XCTest

@testable import Murmur

private final class Peer: @unchecked Sendable {
  let listener: NWListener
  let queue = DispatchQueue(label: "murmur.tests.socket")
  var connection: NWConnection?
  let response: @Sendable (JSONObject) -> [JSONObject]

  init(response: @escaping @Sendable (JSONObject) -> [JSONObject]) throws {
    self.response = response
    let options = NWProtocolWebSocket.Options()
    options.autoReplyPing = true
    let parameters = NWParameters.tcp
    parameters.requiredLocalEndpoint = .hostPort(host: "127.0.0.1", port: .any)
    parameters.defaultProtocolStack.applicationProtocols.insert(options, at: 0)
    listener = try NWListener(using: parameters)
  }

  func start() async throws -> URL {
    try await withCheckedThrowingContinuation { done in
      listener.stateUpdateHandler = { [weak self] state in
        guard let self else { return }
        switch state {
        case .ready:
          self.listener.stateUpdateHandler = nil
          done.resume(returning: URL(string: "ws://127.0.0.1:\(self.listener.port!.rawValue)")!)
        case .failed(let e):
          self.listener.stateUpdateHandler = nil
          done.resume(throwing: e)
        default: break
        }
      }
      listener.newConnectionHandler = { [weak self] connection in
        guard let self else { return }
        self.connection = connection
        connection.start(queue: self.queue)
        self.read(connection)
      }
      listener.start(queue: queue)
    }
  }

  func read(_ connection: NWConnection) {
    connection.receiveMessage { [weak self] data, _, _, error in
      guard let self, error == nil, let data,
        let obj = (try? JSONSerialization.jsonObject(with: data)) as? JSONObject
      else { return }
      for reply in self.response(obj) {
        let content = try! JSONSerialization.data(withJSONObject: reply)
        let context = NWConnection.ContentContext(
          identifier: "text", metadata: [NWProtocolWebSocket.Metadata(opcode: .text)])
        connection.send(
          content: content, contentContext: context, isComplete: true, completion: .idempotent)
      }
      self.read(connection)
    }
  }

  func stop() {
    queue.async {
      self.connection?.cancel()
      self.listener.cancel()
    }
  }
}

final class StreamingTests: XCTestCase {
  @MainActor
  func testResumeWhileEndCallbackRunsPreservesFrameOrder() async throws {
    let peer = try Peer { obj in
      if obj["setup"] != nil { return [["setupComplete": [:]]] }
      let input = obj["realtimeInput"] as? JSONObject
      let payload = (input?["audio"] as? JSONObject)?["data"] as? String
      let text = payload ?? "end"
      return [["serverContent": ["inputTranscription": ["text": text]]]]
    }
    let url = try await peer.start()
    defer { peer.stop() }
    let client = GeminiClient(mode: .verbatim) { _ in URLSession.shared.webSocketTask(with: url) }
    defer { client.close() }
    let done = expectation(description: "收到两段音频和两次结束标记")
    var events: [String] = []
    var endCount = 0
    client.onEvent = { event in
      if case .finalAppend(let text) = event {
        events.append(text)
        if events.count == 5 { done.fulfill() }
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
    await fulfillment(of: [done], timeout: 3)
    XCTAssertEqual(events, ["AQ==", "Ag==", "end", "Aw==", "end"])
    XCTAssertEqual(endCount, 2)
    client.close()
    await connection.value
  }

  @MainActor
  func testBufferOverflowIsTerminalAndReportedOnce() {
    let client = GeminiClient(mode: .verbatim)
    var events: [GeminiEvent] = []
    client.onEvent = { events.append($0) }
    client.appendAudio(Data(repeating: 0, count: 256_000))
    client.appendAudio(Data())
    XCTAssertTrue(events.isEmpty)
    client.appendAudio(Data([1, 2]))
    client.appendAudio(Data([3, 4]))
    XCTAssertTrue(client.closed)
    XCTAssertEqual(events.count, 1)
  }

  @MainActor
  func testCancellationInterruptsPendingVerification() async throws {
    let handshake = expectation(description: "收到握手请求")
    let peer = try Peer { _ in
      handshake.fulfill()
      return []
    }
    let url = try await peer.start()
    defer { peer.stop() }
    let check = Task {
      await GeminiClient.verifyAPIKey("test") { _ in URLSession.shared.webSocketTask(with: url) }
    }
    await fulfillment(of: [handshake], timeout: 3)
    let start = ContinuousClock.now
    check.cancel()
    guard case .failure(let reason) = await check.value else { return XCTFail("应返回取消") }
    XCTAssertEqual(reason.errorDescription, "验证已取消")
    XCTAssertLessThan(start.duration(to: .now), .seconds(1))
  }

  @MainActor
  func testUnconfirmedTailAndSilenceAtObservationDeadline() {
    DeliveryTests.withIsolatedState { state in
      state.phase = .finalizing
      state.concludeObservation()
      XCTAssertEqual(state.phase, .idle)
      XCTAssertTrue(state.drafts.isEmpty)
      for interim in ["", "别发"] {
        state.phase = .finalizing
        state.final = "我想"
        state.interim = interim
        state.lastConfirmation = .now
        state.lastVoice = interim.isEmpty ? .distantFuture : .distantPast
        state.concludeObservation()
        XCTAssertEqual(state.phase, .review)
        XCTAssertEqual(state.drafts.first?.text, "我想" + interim)
        XCTAssertNil(state.clipboard.board.string(forType: .string))
        state.cancel()
      }
    }
  }

  @MainActor
  func testPrefixAndModeSurviveMultipleFinalsAndPreferenceChange() {
    DeliveryTests.withIsolatedState { state in
      for mode in TranscriptionMode.allCases {
        state.phase = .review
        state.final = "前"
        state.interim = "段。"
        XCTAssertNil(state.prepareTranscript(resume: true))
        let client = GeminiClient(mode: mode)
        state.attach(client)
        state.phase = .finalizing
        client.onEvent(.interim("预测"))
        client.finish()
        let generation = state.generation
        XCTAssertTrue(state.prepareTranscript(resume: true) === client)
        XCTAssertGreaterThan(state.generation, generation)
        XCTAssertFalse(client.ending)
        XCTAssertEqual(state.interim, "预测")
        client.onEvent(mode.isSmart ? .finalReplace("甲") : .finalAppend("甲"))
        client.onEvent(mode.isSmart ? .finalReplace("甲乙") : .finalAppend("乙"))
        client.onEvent(.turnComplete)
        XCTAssertEqual(state.phase, .finalizing)
        XCTAssertEqual(state.final, "前段。甲乙")
        XCTAssertEqual(state.interim, "")
        state.mode = mode.isSmart ? .verbatim : .smart
        state.enterReview("测试")
        XCTAssertEqual(state.drafts.first?.mode, mode)
        state.cancel()
      }
    }
  }

  @MainActor
  func testShortPhraseSurvivesSlowHandshakeAfterRelease() async throws {
    let peer = try Peer { obj in
      if obj["setup"] != nil {
        Thread.sleep(forTimeInterval: 1.4)
        return [["setupComplete": [:]]]
      }
      if (obj["realtimeInput"] as? JSONObject)?["audioStreamEnd"] as? Bool == true {
        return [["serverContent": ["inputTranscription": ["text": "先别上线"]]]]
      }
      return []
    }
    let url = try await peer.start()
    defer { peer.stop() }
    let name = UUID().uuidString
    let defaults = try XCTUnwrap(UserDefaults(suiteName: name))
    let board = NSPasteboard.withUniqueName()
    let state = Coordinator(defaults: defaults, clipboard: ClipboardVault(board: board))
    state.soundEnabled = false
    defer {
      state.cancel()
      defaults.removePersistentDomain(forName: name)
      board.releaseGlobally()
    }
    let client = GeminiClient(mode: .verbatim) { _ in URLSession.shared.webSocketTask(with: url) }
    state.phase = .listening
    state.attach(client)
    client.appendAudio(Data([0, 1]))
    Task { await client.run(key: "test") }
    state.finish()
    for _ in 0..<60 where state.phase == .finalizing {
      try await Task.sleep(for: .milliseconds(100))
    }
    XCTAssertEqual(state.drafts.first?.destination, .clipboard)
    XCTAssertEqual(board.string(forType: .string), "先别上线")
  }

  @MainActor
  func testGeminiModesAndAudioEnd() async throws {
    for mode in TranscriptionMode.allCases {
      let peer = try Peer { obj in
        if let setup = obj["setup"] as? JSONObject {
          XCTAssertEqual(
            (setup["inputAudioTranscription"] as? JSONObject)?["mode"] as? String,
            mode.rawValue)
          return [["setupComplete": [:]]]
        }
        let input = obj["realtimeInput"] as? JSONObject
        if input?["audioStreamEnd"] as? Bool == true {
          return [["serverContent": ["inputTranscription": ["text": "嗯，先别上线"]]]]
        }
        XCTAssertEqual(
          (input?["audio"] as? JSONObject)?["mimeType"] as? String,
          "audio/pcm;rate=16000")
        return [["serverContent": ["interimInputTranscription": ["text": "嗯"]]]]
      }
      let url = try await peer.start()
      defer { peer.stop() }
      let client = GeminiClient(mode: mode) { _ in
        URLSession.shared.webSocketTask(with: url)
      }
      let done = expectation(description: "定稿")
      var events: [GeminiEvent] = []
      client.onEvent = { event in
        events.append(event)
        switch event {
        case .finalAppend, .finalReplace, .error:
          done.fulfill()
          client.close()
        default: break
        }
      }
      client.appendAudio(Data([1, 2]))
      client.finish()
      Task { await client.run(key: "test") }
      await fulfillment(of: [done], timeout: 5)
      let expectedFinal: GeminiEvent =
        mode.isSmart ? .finalReplace("嗯，先别上线") : .finalAppend("嗯，先别上线")
      XCTAssertEqual(events, [.ready, .interim("嗯"), expectedFinal])
    }
  }

  @MainActor
  func testLiveKeyVerificationMeasuresRTT() async throws {
    let peer = try Peer { obj in
      if obj["setup"] != nil { return [["setupComplete": [:]]] }
      return []
    }
    let url = try await peer.start()
    defer { peer.stop() }

    let result = await GeminiClient.verifyAPIKey("mock-key") { request in
      XCTAssertEqual(request.value(forHTTPHeaderField: "x-goog-api-key"), "mock-key")
      return URLSession.shared.webSocketTask(with: url)
    }
    switch result {
    case .success(let ms):
      XCTAssertGreaterThan(ms, 0)
    case .failure(let err):
      XCTFail("Expected live key verification to succeed: \(err)")
    }
  }
}
