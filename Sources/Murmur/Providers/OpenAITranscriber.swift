import Foundation
import os

private struct OpenAIServerEnvelope: Decodable {
  struct ErrorBody: Decodable {
    let message: String?
    let code: String?
    let type: String?
  }

  let type: String?
  let item_id: String?
  let previous_item_id: String?
  let delta: String?
  let transcript: String?
  let error: ErrorBody?
}

private final class OpenAIIngressSink: AudioIngressSink, @unchecked Sendable {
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
final class OpenAITranscriber: LiveTranscriber {
  nonisolated static let defaultEndpoint = "wss://api.openai.com/v1/realtime?intent=transcription"

  let provider: TranscriberProvider = .openai
  let sampleRate: Double = TranscriberProvider.openai.sampleRate
  let model: String
  let endpoint: URL

  private let transport: WebSocketTransport
  private let ingress: TranscriberIngress
  private let socketBox = OSAllocatedUnfairLock<URLSessionWebSocketTask?>(initialState: nil)
  private let errorReported = OSAllocatedUnfairLock<Bool>(initialState: false)
  private var started = false
  private var writerTask: Task<Void, Never>?

  /// Tracks transcription items so delta chunks and final `completed` transcripts never duplicate
  /// and honor `previous_item_id` ordering when present while preserving arrival-order fallback.
  private var itemOrder: [String] = []
  private var itemOrderSet = Set<String>()
  private var itemTexts: [String: String] = [:]
  private var previousItemByID: [String: String] = [:]
  /// Maps commit cycle -> server-acknowledged `item_id` from `input_audio_buffer.committed`.
  private var committedItemIDByCycle: [Int: String] = [:]
  /// Every `item_id` for which an `input_audio_buffer.committed` ACK has already been observed
  /// (both bound and explicitly-unbound), ensuring replays NEVER pop `sentCommitCycles` while
  /// keeping late first-time ACKs after `completed` eligible to bind cleanly (Gate 5).
  private var seenCommittedAckItemIDs = Set<String>()
  /// FIFO queue of commit cycles sent on the wire awaiting `input_audio_buffer.committed`.
  private var sentCommitCycles: [Int] = []
  /// Commit cycles sent on the wire that have not yet received `input_audio_buffer.committed`.
  private var unacknowledgedCommitCycles = Set<Int>()
  /// Total `input_audio_buffer.commit` frames sent on this connection.
  private var totalCommitsSent = 0
  /// Committed item IDs (and any referenced `previous_item_id` ancestors) awaiting `.completed`.
  private var pendingCommittedItemIDs = Set<String>()
  /// Item IDs that have emitted streaming `delta` text but have not yet received `.completed`
  /// (prevents a single unmapped commit's first delta from triggering premature 220 ms delivery).
  private var pendingDeltaItemIDs = Set<String>()
  /// Item IDs that have already delivered `conversation.item.input_audio_transcription.completed`.
  private var completedItemIDs = Set<String>()
  /// Cycles for which correlated completion has already been emitted on MainActor (at-most-once fence).
  private var emittedCorrelatedForCycle = Set<Int>()

  private(set) var lastFailure: TranscriberFailure?

  var ready: Bool { ingress.ready }
  var ending: Bool { ingress.ending }
  var endSent: Bool { ingress.endSent }
  var lastPublishedSealID: UInt64 { ingress.lastPublishedSealID }
  var closed: Bool { ingress.closed }
  /// Optional test-only hook invoked on the writer task AFTER `markSealWireSent` and BEFORE
  /// hopping to `@MainActor` to publish `onEndSent()` (nil in production).
  var onBeforeMainSealPublishForTesting: (@Sendable () async -> Void)?

  func hasWireSentEOS(forSealID sealID: UInt64) -> Bool {
    ingress.hasWireSentEOS(forSealID: sealID)
  }
  var audioSendAttempted: Bool { ingress.audioSendAttempted }
  var isUntouchedEmpty: Bool { ingress.isUntouchedEmpty }
  var hasEverAdmittedAudio: Bool { ingress.hasEverAdmittedAudio }
  /// True when there is an explicitly known committed item/predecessor still awaiting transcription,
  /// an active streaming item whose `delta` has not yet received `.completed`, OR multiple commits
  /// across resumes that have not yet all completed/ACKed.
  /// A single uncorrelated commit whose item has received `.completed` (or emitted no incomplete
  /// delta) returns `false` so the proven 220 ms short settle window applies instead of 1.5 s (Gate 5).
  var hasPendingCommittedItems: Bool {
    if !pendingCommittedItemIDs.isEmpty || !pendingDeltaItemIDs.isEmpty { return true }
    if totalCommitsSent > 1
      && (!unacknowledgedCommitCycles.isEmpty || completedItemIDs.count < totalCommitsSent)
    {
      return true
    }
    return false
  }

  private lazy var sinkAdapter: OpenAIIngressSink = OpenAIIngressSink(ingress: ingress) {
    [weak self] in
    Task { @MainActor [weak self] in
      self?.reportFailureOnce(.bufferOverflow)
    }
  }

  var ingressSink: (any AudioIngressSink)? { sinkAdapter }

  var onEndSent: () -> Void = {}
  var onEvent: (TranscriberEvent) -> Void = { _ in }

  init(
    model: String = TranscriberProvider.openai.defaultModel,
    endpoint: URL = URL(string: OpenAITranscriber.defaultEndpoint)!,
    transport: @escaping WebSocketTransport = TranscriberTransport.defaultTransport
  ) {
    self.model = model
    self.endpoint = endpoint
    self.transport = transport
    // Up to 8s of 24kHz Int16 mono pre-roll buffer (384 KB).
    self.ingress = TranscriberIngress(maxBytes: Int(TranscriberProvider.openai.sampleRate) * 2 * 8)
  }

  private nonisolated static func buildSessionUpdateMessage(model: String, sampleRate: Double)
    throws -> String
  {
    let obj: JSONObject = [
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
    ]
    let data = try JSONSerialization.data(withJSONObject: obj)
    return String(decoding: data, as: UTF8.self)
  }

  func run(key: String) async {
    guard !closed, !started else { return }
    started = true

    let endpoint = self.endpoint
    let model = self.model
    let sampleRate = self.sampleRate
    let transport = self.transport
    let ingress = self.ingress
    let socketBox = self.socketBox

    let worker = Task.detached(priority: .userInitiated) { [weak self] in
      var request = URLRequest(url: endpoint)
      request.setValue("Bearer \(key)", forHTTPHeaderField: "Authorization")
      let task = transport(request)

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

      let beforeMainPublish = await MainActor.run { self?.onBeforeMainSealPublishForTesting }
      let writer = Task.detached(priority: .userInitiated) { [weak self] in
        await Self.runWriterLoop(task: task, ingress: ingress) { failure in
          await MainActor.run {
            self?.reportFailureOnce(failure)
          }
        } onCommitDispatched: { cycle in
          await MainActor.run {
            guard let self, !self.closed else { return }
            self.totalCommitsSent += 1
            self.sentCommitCycles.append(cycle)
            self.unacknowledgedCommitCycles.insert(cycle)
          }
        } onSealWireSent: { cycle, epoch, sealID in
          if let beforeMainPublish {
            await beforeMainPublish()
          }
          await MainActor.run {
            self?.handleSealSentOnMain(cycle: cycle, epoch: epoch, sealID: sealID)
          }
        }
      }
      await MainActor.run { [weak self] in
        guard let self else { return }
        if self.closed {
          writer.cancel()
        } else {
          self.writerTask = writer
        }
      }

      let decoder = JSONDecoder()
      do {
        let setupText = try Self.buildSessionUpdateMessage(model: model, sampleRate: sampleRate)
        try await task.send(.string(setupText))

        receiveLoop: while !ingress.closed {
          let message = try await task.receive()
          let data: Data
          switch message {
          case .data(let d): data = d
          case .string(let s): data = Data(s.utf8)
          @unknown default: continue
          }
          guard !ingress.closed else { break }

          guard let env = try? decoder.decode(OpenAIServerEnvelope.self, from: data),
            let eventType = env.type
          else { continue }

          switch eventType {
          case "session.updated":
            ingress.markReady()
            await MainActor.run { [weak self] in
              guard let self, !self.closed else { return }
              self.onEvent(.ready)
            }

          case "input_audio_buffer.committed":
            if let itemID = env.item_id, !itemID.isEmpty {
              let prevID = env.previous_item_id
              let postAckCycle = await MainActor.run { [weak self] () -> Int? in
                guard let self, !self.closed else { return nil }
                let previousCombined = self.joinedTranscript()
                self.recordCommittedItem(itemID: itemID, previousItemID: prevID)
                let reordered = self.joinedTranscript()
                if reordered != previousCombined && (!reordered.isEmpty || !previousCombined.isEmpty)
                {
                  self.onEvent(.transcript(reordered))
                }
                let currentCycle = self.ingress.currentCycle
                if self.isCurrentCycleFullyCorrelated(currentCycle),
                  !self.emittedCorrelatedForCycle.contains(currentCycle)
                {
                  return currentCycle
                }
                return nil
              }
              if let checkedCycle = postAckCycle {
                let decision = ingress.handleServerCompletion(
                  correlated: true, expectedCycle: checkedCycle)
                if decision.publishNow {
                  await MainActor.run { [weak self] in
                    guard let self, !self.closed, self.ingress.currentCycle == decision.cycle else {
                      return
                    }
                    guard self.isCurrentCycleFullyCorrelated(decision.cycle),
                      self.emittedCorrelatedForCycle.insert(decision.cycle).inserted
                    else { return }
                    self.onEvent(.completed(correlated: true))
                  }
                }
              }
            }

          case "conversation.item.input_audio_transcription.delta":
            let itemID = env.item_id ?? "__default__"
            let delta = env.delta
            await MainActor.run { [weak self] in
              guard let self, !self.closed else { return }
              if !self.completedItemIDs.contains(itemID) {
                self.pendingDeltaItemIDs.insert(itemID)
              }
              if let delta, !delta.isEmpty {
                self.ensureItemInOrder(itemID)
                self.itemTexts[itemID, default: ""] += delta
                self.onEvent(.transcript(self.joinedTranscript()))
              }
            }

          case "conversation.item.input_audio_transcription.completed":
            let itemID = env.item_id ?? "__default__"
            let transcript = env.transcript
            let correlationCheck = await MainActor.run { [weak self] () -> (Bool, Int)? in
              guard let self, !self.closed else { return nil }
              self.completedItemIDs.insert(itemID)
              self.pendingCommittedItemIDs.remove(itemID)
              self.pendingDeltaItemIDs.remove(itemID)
              if let transcript {
                let previousCombined = self.joinedTranscript()
                self.ensureItemInOrder(itemID)
                self.itemTexts[itemID] = transcript
                let combined = self.joinedTranscript()
                // Publish both non-empty final text AND explicit empty retractions that clear
                // earlier provisional deltas (while preserving `transcript == nil` omission!).
                if !combined.isEmpty || combined != previousCombined {
                  self.onEvent(.transcript(combined))
                }
              }
              let currentCycle = self.ingress.currentCycle
              return (self.isCurrentCycleFullyCorrelated(currentCycle), currentCycle)
            }

            if let (correlated, checkedCycle) = correlationCheck {
              let decision = ingress.handleServerCompletion(
                correlated: correlated, expectedCycle: checkedCycle)
              if decision.publishNow {
                await MainActor.run { [weak self] in
                  guard let self, !self.closed, self.ingress.currentCycle == decision.cycle else {
                    return
                  }
                  let effectiveCorrelated =
                    correlated
                    && self.isCurrentCycleFullyCorrelated(decision.cycle)
                    && self.emittedCorrelatedForCycle.insert(decision.cycle).inserted
                  self.onEvent(.completed(correlated: effectiveCorrelated))
                }
              }
            }

          case "conversation.item.input_audio_transcription.failed":
            let detail = env.error?.message ?? "OpenAI 转写失败"
            let failure = TranscriberFailure.classify(serverMessage: detail)
            await MainActor.run { [weak self] in
              self?.reportFailureOnce(failure)
            }
            break receiveLoop

          case "error":
            let detail = env.error?.message ?? "OpenAI 返回错误"
            let failure = TranscriberFailure.classify(serverMessage: detail)
            await MainActor.run { [weak self] in
              self?.reportFailureOnce(failure)
            }
            break receiveLoop

          default:
            break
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
    }

    await worker.value
  }

  private nonisolated static func runWriterLoop(
    task: URLSessionWebSocketTask,
    ingress: TranscriberIngress,
    onFailure: @Sendable (TranscriberFailure) async -> Void,
    onCommitDispatched: @Sendable (Int) async -> Void,
    onSealWireSent: @Sendable (Int, UInt64, UInt64) async -> Void
  ) async {
    while !ingress.closed && !Task.isCancelled {
      switch ingress.popNextForWriter() {
      case .closed:
        return
      case .park:
        await ingress.waitForWriterWork()
      case .audio(let epoch, _, _, let data):
        let payload = AudioFrameEncoder.encodeOpenAIAudio(data)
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
      case .seal(let epoch, let cycle, _, let sealID):
        await onCommitDispatched(cycle)
        do {
          try await task.send(.string(AudioFrameEncoder.openAICommit))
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

  private func ensureItemInOrder(_ itemID: String) {
    if itemOrderSet.insert(itemID).inserted {
      itemOrder.append(itemID)
    }
  }

  private func recordCommittedItem(itemID: String, previousItemID: String?) {
    // Strictly idempotent for ANY replayed ACK (whether previously bound to a cycle OR observed
    // unbound when `sentCommitCycles` was empty): NEVER pop a subsequent cycle's FIFO slot!
    // Uses `seenCommittedAckItemIDs` (separate from `completedItemIDs`) so a legitimate first ACK
    // arriving late after `.completed` still binds normally.
    guard seenCommittedAckItemIDs.insert(itemID).inserted else {
      if let previousItemID, !previousItemID.isEmpty, previousItemByID[itemID] == nil {
        previousItemByID[itemID] = previousItemID
        if !completedItemIDs.contains(previousItemID) {
          pendingCommittedItemIDs.insert(previousItemID)
        }
      }
      return
    }

    // Bind strictly to an awaiting locally-dispatched commit cycle in FIFO order. An unsolicited
    // ACK with no awaiting local commit stays explicitly unbound and MUST NOT claim `currentCycle`!
    if !sentCommitCycles.isEmpty {
      let targetCycle = sentCommitCycles.removeFirst()
      unacknowledgedCommitCycles.remove(targetCycle)
      committedItemIDByCycle[targetCycle] = itemID
    }

    if !completedItemIDs.contains(itemID) {
      pendingCommittedItemIDs.insert(itemID)
    }
    if let previousItemID, !previousItemID.isEmpty {
      previousItemByID[itemID] = previousItemID
      if !completedItemIDs.contains(previousItemID) {
        pendingCommittedItemIDs.insert(previousItemID)
      }
    }
    ensureItemInOrder(itemID)
  }

  /// Concatenates items using `previous_item_id` chain when available, falling back cleanly to
  /// arrival order (`StreamingTests:389-426`).
  private func joinedTranscript() -> String {
    guard !previousItemByID.isEmpty, itemOrder.count > 1 else {
      return itemOrder.compactMap { itemTexts[$0] }.joined()
    }
    // Build next-pointer map for items present in `itemOrder`.
    let present = Set(itemOrder)
    var nextByPrev: [String: [String]] = [:]
    var hasValidPrev = Set<String>()
    for id in itemOrder {
      if let prev = previousItemByID[id], present.contains(prev), prev != id {
        nextByPrev[prev, default: []].append(id)
        hasValidPrev.insert(id)
      }
    }
    var ordered: [String] = []
    ordered.reserveCapacity(itemOrder.count)
    var visited = Set<String>()

    func visitChain(from start: String) {
      var stack = [start]
      while !stack.isEmpty {
        let cur = stack.removeLast()
        guard visited.insert(cur).inserted else { continue }
        ordered.append(cur)
        if let children = nextByPrev[cur] {
          for child in children.reversed() {
            stack.append(child)
          }
        }
      }
    }

    for id in itemOrder where !hasValidPrev.contains(id) {
      visitChain(from: id)
    }
    for id in itemOrder where !visited.contains(id) {
      visitChain(from: id)
    }
    return ordered.compactMap { itemTexts[$0] }.joined()
  }

  /// Correlated fast-delivery predicate: current cycle's commit is explicitly ACKed AND every
  /// known committed item, ancestor, AND in-flight streaming delta item has completed (Gate 5).
  private func isCurrentCycleFullyCorrelated(_ cycle: Int) -> Bool {
    guard let committedID = committedItemIDByCycle[cycle] else { return false }
    return unacknowledgedCommitCycles.isEmpty
      && pendingCommittedItemIDs.isEmpty
      && pendingDeltaItemIDs.isEmpty
      && completedItemIDs.contains(committedID)
  }

  private func handleSealSentOnMain(cycle: Int, epoch: UInt64, sealID: UInt64) {
    guard ingress.beginMainSealPublish(cycle: cycle, epoch: epoch, sealID: sealID) else { return }
    onEndSent()
    if let stashed = ingress.completeMainSealPublish(cycle: cycle, epoch: epoch) {
      let effectiveCorrelated =
        stashed.correlated
        && isCurrentCycleFullyCorrelated(cycle)
        && emittedCorrelatedForCycle.insert(cycle).inserted
      onEvent(.completed(correlated: effectiveCorrelated))
    }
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
    onEvent(.error(failure.userMessage))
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
    writerTask?.cancel()
    writerTask = nil
  }
}
