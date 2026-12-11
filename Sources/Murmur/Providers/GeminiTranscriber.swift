import Foundation
import os

private struct EmptyJSONObject: Decodable {}

private struct GeminiServerEnvelope: Decodable {
  struct ErrorBody: Decodable {
    let code: Int?
    let message: String?
  }
  struct TextChunk: Decodable {
    let text: String?
  }
  struct ServerContent: Decodable {
    let inputTranscription: TextChunk?
    let turnComplete: Bool?
    let generationComplete: Bool?
  }
  struct GoAway: Decodable {
    let timeLeft: String?
  }

  let error: ErrorBody?
  let setupComplete: EmptyJSONObject?
  let serverContent: ServerContent?
  let goAway: GoAway?
}

/// Non-isolated sink adapter allowing CoreAudio tap threads and `captureControlQueue` to enqueue
/// PCM / EOS directly into `TranscriberIngress` without hopping through `@MainActor`.
private final class GeminiIngressSink: AudioIngressSink, @unchecked Sendable {
  let ingress: TranscriberIngress
  let onOverflow: @Sendable () -> Void

  init(ingress: TranscriberIngress, onOverflow: @escaping @Sendable () -> Void) {
    self.ingress = ingress
    self.onOverflow = onOverflow
  }

  var isUntouchedEmptyFromProducer: Bool {
    ingress.isUntouchedEmpty
  }

  @discardableResult
  func enqueueAudioFromProducer(_ data: Data) -> Bool {
    switch ingress.enqueueAudio(data) {
    case .accepted:
      return true
    case .ignored:
      return false
    case .overflow:
      onOverflow()
      return false
    }
  }

  func enqueueSealFromProducer(sealID: UInt64) {
    _ = ingress.enqueueSeal(sealID: sealID)
  }

  func resumeAudioFromProducer() {
    _ = ingress.resumeAudio()
  }

  func extractUnattemptedPendingFromProducer() -> UnattemptedTransfer? {
    ingress.extractUnattemptedPending()
  }

  @discardableResult
  func importUnattemptedTransferFromProducer(
    _ transfer: UnattemptedTransfer,
    forceSealIfOpen: Bool,
    fallbackSealID: UInt64
  ) -> Bool {
    ingress.importUnattemptedTransfer(
      transfer, forceSealIfOpen: forceSealIfOpen, fallbackSealID: fallbackSealID)
  }
}

@MainActor
final class GeminiTranscriber: LiveTranscriber {
  nonisolated static let defaultEndpoint =
    "wss://generativelanguage.googleapis.com/ws/google.ai.generativelanguage.v1beta.GenerativeService.BidiGenerateContent"
  nonisolated static let maxInboundMessageBytes = 1 * 1024 * 1024
  nonisolated static let maxTranscriptCharacters = 200_000

  let provider: TranscriberProvider = .gemini
  let sampleRate: Double = TranscriberProvider.gemini.sampleRate
  let model: String
  let endpoint: URL

  private let transport: WebSocketTransport
  private let ingress: TranscriberIngress
  private let socketBox = OSAllocatedUnfairLock<URLSessionWebSocketTask?>(initialState: nil)
  private let writerTaskBox = OSAllocatedUnfairLock<Task<Void, Never>?>(initialState: nil)
  private let errorReported = OSAllocatedUnfairLock<Bool>(initialState: false)
  private var accumulated = ""
  private var started = false

  private(set) var lastFailure: TranscriberFailure?

  var ready: Bool { ingress.ready }
  var ending: Bool { ingress.ending }
  var endSent: Bool { ingress.endSent }
  var lastPublishedSealID: UInt64 { ingress.lastPublishedSealID }
  var closed: Bool { ingress.closed }
  /// Optional test-only hook invoked on the writer task AFTER `markSealWireSent` and BEFORE
  /// hopping to `@MainActor` to publish `onEndSent()` (nil in production).
  private let beforeMainSealPublishBox = OSAllocatedUnfairLock<(@Sendable () async -> Void)?>(
    initialState: nil)
  var onBeforeMainSealPublishForTesting: (@Sendable () async -> Void)? {
    get { beforeMainSealPublishBox.withLock { $0 } }
    set { beforeMainSealPublishBox.withLock { $0 = newValue } }
  }

  func hasWireSentEOS(forSealID sealID: UInt64) -> Bool {
    ingress.hasWireSentEOS(forSealID: sealID)
  }
  var audioSendAttempted: Bool { ingress.audioSendAttempted }
  var isUntouchedEmpty: Bool { ingress.isUntouchedEmpty }
  var hasEverAdmittedAudio: Bool { ingress.hasEverAdmittedAudio }

  private lazy var sinkAdapter: GeminiIngressSink = GeminiIngressSink(ingress: ingress) {
    [weak self] in
    Task { @MainActor [weak self] in
      self?.handleOverflowOnMain()
    }
  }

  var ingressSink: (any AudioIngressSink)? { sinkAdapter }

  var onEndSent: () -> Void = {}
  var onEvent: (TranscriberEvent) -> Void = { _ in }
  var onGoAway: (() -> Void)?

  init(
    model: String = TranscriberProvider.gemini.defaultModel,
    endpoint: URL = URL(string: GeminiTranscriber.defaultEndpoint)!,
    transport: @escaping WebSocketTransport = TranscriberTransport.defaultTransport
  ) {
    self.model = model
    self.endpoint = endpoint
    self.transport = transport
    // Up to 8s of 16kHz Int16 mono pre-roll buffer (256 KB).
    self.ingress = TranscriberIngress(maxBytes: Int(TranscriberProvider.gemini.sampleRate) * 2 * 8)
  }

  private nonisolated static func buildSetupMessage(model: String) throws -> String {
    let modelResource = model.hasPrefix("models/") ? model : "models/" + model
    let isTranscribeModel = model.localizedCaseInsensitiveContains("transcribe")
    var generationConfig: JSONObject = ["responseModalities": ["TEXT"]]
    if !isTranscribeModel {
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
    let data = try JSONSerialization.data(withJSONObject: ["setup": setup])
    return String(decoding: data, as: UTF8.self)
  }

  func run(key: String) async {
    guard !closed, !started else { return }
    started = true

    let endpoint = self.endpoint
    let model = self.model
    let transport = self.transport
    let ingress = self.ingress
    let socketBox = self.socketBox
    let writerTaskBox = self.writerTaskBox
    let beforeMainPublishBox = self.beforeMainSealPublishBox

    // Create and start WebSocket + setup + receive/writer loops on background executor so
    // synchronous MainActor work never delays TCP/TLS/setup handshakes.
    let worker = Task.detached(priority: .userInitiated) { [weak self] in
      var request = URLRequest(url: endpoint)
      request.setValue(key, forHTTPHeaderField: "x-goog-api-key")
      let task = transport(request)
      task.maximumMessageSize = Self.maxInboundMessageBytes

      let installed = socketBox.withLock { slot -> Bool in
        guard !ingress.closed else { return false }
        slot = task
        return true
      }
      guard installed else {
        task.cancel(with: .goingAway, reason: nil)
        return
      }
      ingress.recordNetworkStartIfAttached()
      task.resume()

      let writer = Task.detached(priority: .userInitiated) { [weak self] in
        await Self.runWriterLoop(task: task, ingress: ingress) { failure in
          await MainActor.run {
            self?.reportFailureOnce(failure)
          }
        } onSealWireSent: { cycle, epoch, sealID in
          if let hook = beforeMainPublishBox.withLock({ $0 }) {
            await hook()
          }
          await MainActor.run {
            self?.handleSealSentOnMain(cycle: cycle, epoch: epoch, sealID: sealID)
          }
        }
      }
      let writerInstalled = writerTaskBox.withLock { slot -> Bool in
        guard !ingress.closed else { return false }
        slot = writer
        return true
      }
      if !writerInstalled {
        writer.cancel()
        await writer.value
        return
      }

      let decoder = JSONDecoder()
      do {
        let setupText = try Self.buildSetupMessage(model: model)
        try await task.send(.string(setupText))

        while !ingress.closed {
          let message = try await task.receive()
          let data: Data
          switch message {
          case .data(let d): data = d
          case .string(let s): data = Data(s.utf8)
          @unknown default: continue
          }
          guard !ingress.closed else { break }
          guard data.count <= Self.maxInboundMessageBytes else {
            await MainActor.run { [weak self] in
              self?.reportFailureOnce(.protocolError(statusCode: nil))
            }
            break
          }

          guard let env = try? decoder.decode(GeminiServerEnvelope.self, from: data) else {
            continue
          }
          if let err = env.error {
            let failure = TranscriberFailure.classify(
              serverMessage: err.message ?? "Google 返回错误",
              statusCode: err.code
            )
            await MainActor.run { [weak self] in
              self?.reportFailureOnce(failure)
            }
            break
          }
          if env.goAway != nil {
            await MainActor.run { [weak self] in
              self?.onGoAway?()
            }
          }
          if env.setupComplete != nil {
            ingress.markReady()
            await MainActor.run { [weak self] in
              guard let self, !self.closed else { return }
              self.onEvent(.ready)
            }
          }
          if let body = env.serverContent {
            let finalText = body.inputTranscription?.text
            let turnDone = (body.turnComplete == true) || (body.generationComplete == true)

            if let finalText, !finalText.isEmpty {
              let exceededCap = await MainActor.run { [weak self] () -> Bool in
                guard let self, !self.closed else { return false }
                let remaining = Self.maxTranscriptCharacters - self.accumulated.count
                if remaining <= 0 {
                  self.reportFailureOnce(.protocolError(statusCode: nil))
                  return true
                }
                if finalText.count > remaining {
                  self.accumulated += String(finalText.prefix(remaining))
                  self.onEvent(.transcript(self.accumulated))
                  self.reportFailureOnce(.protocolError(statusCode: nil))
                  return true
                }
                self.accumulated += finalText
                self.onEvent(.transcript(self.accumulated))
                return false
              }
              if exceededCap { break }
            }
            if turnDone {
              // Gemini boolean turnComplete/generationComplete is uncorrelated (Gate 5).
              let decision = ingress.handleServerCompletion(correlated: false)
              if decision.publishNow {
                await MainActor.run { [weak self] in
                  guard let self, !self.closed, self.ingress.currentCycle == decision.cycle else {
                    return
                  }
                  self.onEvent(.completed(correlated: false))
                }
              }
            }
          }
        }
      } catch {
        if !ingress.closed {
          let httpStatus = (task.response as? HTTPURLResponse)?.statusCode
          let retryAfter = (task.response as? HTTPURLResponse)?
            .value(forHTTPHeaderField: "Retry-After")
            .flatMap(TimeInterval.init)
          let failure = TranscriberFailure.classify(
            error: error, httpStatus: httpStatus, retryAfter: retryAfter)
          await MainActor.run { [weak self] in
            self?.reportFailureOnce(failure)
          }
        }
      }

      writer.cancel()
      await writer.value
      writerTaskBox.withLock { $0 = nil }
    }

    await worker.value
  }

  private nonisolated static func runWriterLoop(
    task: URLSessionWebSocketTask,
    ingress: TranscriberIngress,
    onFailure: @Sendable (TranscriberFailure) async -> Void,
    onSealWireSent: @Sendable (Int, UInt64, UInt64) async -> Void
  ) async {
    while !ingress.closed && !Task.isCancelled {
      switch ingress.popNextForWriter() {
      case .closed:
        return
      case .park:
        await ingress.waitForWriterWork()
      case .audio(let epoch, _, _, let data):
        let payload = AudioFrameEncoder.encodeGeminiAudio(data)
        do {
          try await task.send(.string(payload))
          ingress.finishAudioSend(byteCount: data.count, epoch: epoch)
        } catch {
          if !ingress.closed {
            let failure = TranscriberFailure.classify(error: error)
            await onFailure(failure)
          }
          return
        }
      case .seal(let epoch, let cycle, _, let sealID, _):
        do {
          try await task.send(.string(AudioFrameEncoder.geminiAudioStreamEnd))
          if ingress.markSealWireSent(cycle: cycle, epoch: epoch, sealID: sealID) {
            await onSealWireSent(cycle, epoch, sealID)
          }
        } catch {
          if !ingress.closed {
            let failure = TranscriberFailure.classify(error: error)
            await onFailure(failure)
          }
          return
        }
      }
    }
  }

  private func handleSealSentOnMain(cycle: Int, epoch: UInt64, sealID: UInt64) {
    guard ingress.beginMainSealPublish(cycle: cycle, epoch: epoch, sealID: sealID) else { return }
    onEndSent()
    // Re-verify cycle and release any stashed completion ONLY after onEndSent() finishes (Gate 5).
    if let stashed = ingress.completeMainSealPublish(cycle: cycle, epoch: epoch) {
      onEvent(.completed(correlated: stashed.correlated))
    }
  }

  private func handleOverflowOnMain() {
    reportFailureOnce(.bufferOverflow)
  }

  private func reportFailureOnce(_ failure: TranscriberFailure) {
    guard failure == .bufferOverflow || !closed else { return }
    let shouldEmit = errorReported.withLock { reported -> Bool in
      guard !reported else { return false }
      reported = true
      return true
    }
    guard shouldEmit else { return }
    lastFailure = failure
    // Notice: callers inspecting `extractUnattemptedPending()` inside `onEvent(.error)` can still
    // atomically transfer un-attempted PCM before `close()` clears the queue (Gate 6).
    let rawError = failure.userMessage
    onEvent(.error(rawError))
    close()
  }

  func appendAudio(_ data: Data) {
    switch ingress.enqueueAudio(data) {
    case .accepted, .ignored:
      break
    case .overflow:
      reportFailureOnce(.bufferOverflow)
    }
  }

  func finish() {
    finish(sealID: 0)
  }

  func finish(sealID: UInt64) {
    _ = ingress.enqueueSeal(sealID: sealID)
  }

  func resumeAudio() {
    _ = ingress.resumeAudio()
  }

  func extractUnattemptedPending() -> UnattemptedTransfer? {
    ingress.extractUnattemptedPending()
  }

  @discardableResult
  func importUnattemptedTransfer(_ transfer: UnattemptedTransfer, forceSealIfOpen: Bool) -> Bool {
    importUnattemptedTransfer(transfer, forceSealIfOpen: forceSealIfOpen, fallbackSealID: 0)
  }

  @discardableResult
  func importUnattemptedTransfer(
    _ transfer: UnattemptedTransfer,
    forceSealIfOpen: Bool,
    fallbackSealID: UInt64
  ) -> Bool {
    ingress.importUnattemptedTransfer(
      transfer, forceSealIfOpen: forceSealIfOpen, fallbackSealID: fallbackSealID)
  }

  func attachMetrics(_ metrics: LatencyMetrics?, traceID: UInt64) {
    ingress.attachMetrics(metrics, traceID: traceID)
  }

  func close() {
    ingress.close()
    let task = socketBox.withLock { slot -> URLSessionWebSocketTask? in
      let current = slot
      slot = nil
      return current
    }
    task?.cancel(with: .goingAway, reason: nil)
    let writer = writerTaskBox.withLock { slot -> Task<Void, Never>? in
      let current = slot
      slot = nil
      return current
    }
    writer?.cancel()
  }
}
