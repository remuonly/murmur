import Foundation
import os

typealias JSONObject = [String: Any]
typealias WebSocketTransport = @Sendable (URLRequest) -> URLSessionWebSocketTask

enum TranscriberFailure: Equatable, Sendable {
  case auth(statusCode: Int?)
  case rateLimited(retryAfter: TimeInterval?)
  case quota
  case transient(code: Int?)
  case protocolError(statusCode: Int?)
  case bufferOverflow
  case timeout

  var isRetryableBeforeAudioSend: Bool {
    switch self {
    case .transient, .timeout:
      return true
    case .auth, .rateLimited, .quota, .protocolError, .bufferOverflow:
      return false
    }
  }

  /// Safe, user-facing localized diagnostic string (never echoes raw provider payloads or URLs).
  var userMessage: String {
    switch self {
    case .auth(let code):
      if let code { return "鉴权失败（HTTP \(code)），请检查 API Key" }
      return "鉴权失败，请检查 API Key"
    case .rateLimited:
      return "请求触发限流（HTTP 429），请稍后再试"
    case .quota:
      return "API 配额不足，请检查账户额度"
    case .transient(let code):
      if let code { return "网络连接中断（\(code)）" }
      return "网络连接中断"
    case .protocolError(let code):
      if let code { return "转写服务返回错误（\(code)）" }
      return "转写服务返回协议错误"
    case .bufferOverflow:
      return "网络未能及时接收音频"
    case .timeout:
      return "连接超时"
    }
  }

  /// Strict low-cardinality allowlisted code safe for OSLog and disk logs (never contains raw
  /// provider payloads, URLs, transcripts, or secrets).
  var logCode: String {
    switch self {
    case .auth(let code):
      return "auth_\(code.map(String.init) ?? "unknown")"
    case .rateLimited:
      return "rate_limited"
    case .quota:
      return "quota"
    case .transient(let code):
      if let code { return "transient_disconnect_\(code)" }
      return "transient_disconnect"
    case .protocolError(let code):
      if let code { return "protocol_error_\(code)" }
      return "protocol_error"
    case .bufferOverflow:
      return "buffer_overflow"
    case .timeout:
      return "timeout"
    }
  }

  static func classify(error: Error, httpStatus: Int? = nil, retryAfter: TimeInterval? = nil)
    -> TranscriberFailure
  {
    if let status = httpStatus {
      if status == 401 || status == 403 { return .auth(statusCode: status) }
      if status == 429 { return .rateLimited(retryAfter: retryAfter) }
    }
    if let murmurErr = error as? MurmurError {
      return classify(serverMessage: murmurErr.errorDescription ?? "", statusCode: httpStatus)
    }
    let ns = error as NSError
    if ns.domain == NSURLErrorDomain && ns.code == NSURLErrorTimedOut {
      return .timeout
    }
    if ns.domain == NSURLErrorDomain || ns.domain == NSPOSIXErrorDomain {
      return .transient(code: ns.code)
    }
    return .transient(code: httpStatus ?? ns.code)
  }

  static func classify(serverMessage: String, statusCode: Int? = nil) -> TranscriberFailure {
    if let statusCode {
      if statusCode == 401 || statusCode == 403 { return .auth(statusCode: statusCode) }
      if statusCode == 429 { return .rateLimited(retryAfter: nil) }
    }
    let lower = serverMessage.lowercased()
    if lower.contains("api key") || lower.contains("unauthorized") || lower.contains("invalid_api_key")
      || lower.contains("permission denied") || lower.contains("unauthenticated")
    {
      return .auth(statusCode: statusCode)
    }
    if lower.contains("quota") || lower.contains("insufficient_quota") || lower.contains("billing")
    {
      return .quota
    }
    if lower.contains("rate limit") || lower.contains("resource exhausted") || lower.contains("429")
    {
      return .rateLimited(retryAfter: nil)
    }
    return .protocolError(statusCode: statusCode)
  }
}

enum TranscriberEvent: Sendable, Equatable {
  case ready
  /// Full verbatim transcript accumulated by this live session so far (never rendered in the HUD).
  case transcript(String)
  /// Server signaled completion. `correlated == true` ONLY when unambiguously correlated to the
  /// current cycle's commit (e.g., OpenAI `input_audio_buffer.committed` `item_id` match).
  case completed(correlated: Bool)
  case error(String)
}

enum TranscriberTransport {
  /// Dedicated reusable URLSession for realtime WebSocket streaming (preserves system proxy and
  /// default cookie handling for cookie-authenticated proxies while avoiding shared cache contention).
  static let sharedSession: URLSession = {
    let config = URLSessionConfiguration.default
    config.urlCache = nil
    config.requestCachePolicy = .reloadIgnoringLocalCacheData
    config.waitsForConnectivity = false
    config.timeoutIntervalForRequest = 30
    return URLSession(configuration: config)
  }()

  static let defaultTransport: WebSocketTransport = { request in
    sharedSession.webSocketTask(with: request)
  }
}

/// Exact ordered command snapshot extracted atomically BEFORE closing a failed connection when
/// `audioSendAttempted == false`, preserving multi-cycle `audio` + `seal` boundaries and open
/// cycle state cleanly (Gates 4 & 6).
struct UnattemptedTransfer: Sendable {
  let commands: [TranscriberIngress.Command]
  let currentCycle: Int
  let isEnding: Bool
  let nextSeq: UInt64
  let lastAdmittedSeq: UInt64

  var chunks: [Data] {
    commands.compactMap {
      if case .audio(_, _, let data) = $0 { return data }
      return nil
    }
  }

  var hadPendingSeal: Bool {
    commands.contains {
      if case .seal = $0 { return true }
      return false
    }
  }
}

/// Thread-safe audio/seal submission handle that CoreAudio tap threads and `captureControlQueue`
/// can invoke directly without hopping through `@MainActor` (Gates 3 & 4).
protocol AudioIngressSink: AnyObject, Sendable {
  var isUntouchedEmptyFromProducer: Bool { get }
  func resumeAudioFromProducer()
  @discardableResult
  func enqueueAudioFromProducer(_ data: Data) -> Bool
  func enqueueSealFromProducer(sealID: UInt64)
  func extractUnattemptedPendingFromProducer() -> UnattemptedTransfer?
  @discardableResult
  func importUnattemptedTransferFromProducer(
    _ transfer: UnattemptedTransfer,
    forceSealIfOpen: Bool,
    fallbackSealID: UInt64
  ) -> Bool
}

extension AudioIngressSink {
  func enqueueSealFromProducer() {
    enqueueSealFromProducer(sealID: 0)
  }

  @discardableResult
  func importUnattemptedTransferFromProducer(
    _ transfer: UnattemptedTransfer,
    forceSealIfOpen: Bool
  ) -> Bool {
    importUnattemptedTransferFromProducer(
      transfer, forceSealIfOpen: forceSealIfOpen, fallbackSealID: 0)
  }
}

/// Single `OSAllocatedUnfairLock`-guarded admission gate & `$O(1)$` FIFO command stream shared by
/// all producers (tap thread, `@MainActor` facade, `captureControlQueue` drain/seal) and consumed
/// by a single background writer task (Gates 3, 4, 5, 6).
final class TranscriberIngress: Sendable {
  enum Command: Sendable {
    case audio(cycle: Int, seq: UInt64, data: Data)
    case seal(cycle: Int, lastSeq: UInt64, sealID: UInt64)
  }

  enum EosState: Equatable, Sendable {
    case open
    case inFlight(cycle: Int)
    /// Wire send completed, awaiting MainActor `onEndSent()` publication before releasing completions.
    case wireSentAwaitingPublish(cycle: Int)
    /// `onEndSent()` has executed on MainActor for `cycle`; subsequent completions publish immediately.
    case published(cycle: Int)
  }

  enum EnqueueOutcome: Sendable {
    case accepted(seq: UInt64, shouldWakeWriter: Bool)
    case ignored
    case overflow
  }

  enum SealOutcome: Sendable {
    case accepted(cycle: Int, lastSeq: UInt64, shouldWakeWriter: Bool)
    case ignored
  }

  enum WriterPop: Sendable {
    case audio(epoch: UInt64, cycle: Int, seq: UInt64, data: Data)
    case seal(epoch: UInt64, cycle: Int, lastSeq: UInt64, sealID: UInt64, hadAudioInCycle: Bool)
    case park
    case closed
  }

  struct State: Sendable {
    var ready = false
    var ending = false
    var endSent = false
    var closed = false
    var cycle = 0
    var epoch: UInt64 = 1
    var nextSeq: UInt64 = 0
    var lastAdmittedSeq: UInt64 = 0
    var queuedBytes = 0
    let maxBytes: Int
    var hasEverAdmittedAudio = false
    /// Cycles in which at least one audio frame was admitted to this ingress (used so OpenAI
    /// Realtime never sends `input_audio_buffer.commit` on an empty buffer, which triggers a server
    /// protocol error, while still preserving causal EOS publication & pre-send failover semantics).
    var cyclesWithAudio = Set<Int>()
    var audioSendAttempted = false
    /// Command cycle of the most recent `.seal` popped for wire transmission (`nil` if no EOS was
    /// attempted yet). Scoped by cycle so an empty cycle-0 EOS NEVER blocks pre-send failover for a
    /// resumed cycle-1 segment whose audio has not yet been attempted on the wire (Gate 6).
    var lastAttemptedEosCycle: Int? = nil
    var firstAudioFrameSent = false
    var hasInFlightSend = false
    var eosState: EosState = .open
    /// Seal IDs whose EOS frame has completed `socket.send` on the wire (including before MainActor
    /// publishes `onEndSent()`), used by EOS send watchdogs so wire-sent EOS never false-timeouts!
    var wireSentSealIDs = Set<UInt64>()
    /// Seal ID most recently published to MainActor via `beginMainSealPublish` before `onEndSent()`.
    var lastPublishedSealID: UInt64 = 0
    var pendingCompletion: (cycle: Int, correlated: Bool)?
    var deque = RingDeque<Command>(initialCapacity: 32)
    var writerContinuation: CheckedContinuation<Void, Never>?
    var metrics: LatencyMetrics?
    var traceID: UInt64 = 0
  }

  private let lock: OSAllocatedUnfairLock<State>

  init(maxBytes: Int) {
    self.lock = OSAllocatedUnfairLock(initialState: State(maxBytes: maxBytes))
  }

  func attachMetrics(_ metrics: LatencyMetrics?, traceID: UInt64) {
    lock.withLock { s in
      s.metrics = metrics
      s.traceID = traceID
    }
  }

  func recordNetworkStartIfAttached() {
    let target = lock.withLock { s -> (LatencyMetrics, UInt64)? in
      guard let m = s.metrics, s.traceID > 0 else { return nil }
      return (m, s.traceID)
    }
    target?.0.recordNetworkStart(target!.1)
  }

  var ready: Bool { lock.withLock { $0.ready } }
  var ending: Bool { lock.withLock { $0.ending } }
  var endSent: Bool { lock.withLock { $0.endSent } }
  var lastPublishedSealID: UInt64 { lock.withLock { $0.lastPublishedSealID } }
  var closed: Bool { lock.withLock { $0.closed } }

  /// Lock-guarded check for EOS wire transmission (covering both `.wireSentAwaitingPublish` and
  /// `.published`), fenced by monotonic `sealID` when non-zero (Gate 3/G5).
  func hasWireSentEOS(forSealID sealID: UInt64) -> Bool {
    lock.withLock { s in
      if sealID > 0 {
        return s.wireSentSealIDs.contains(sealID)
      }
      switch s.eosState {
      case .wireSentAwaitingPublish(let c), .published(let c):
        return c == s.cycle
      default:
        return false
      }
    }
  }
  var currentCycle: Int { lock.withLock { $0.cycle } }
  var queuedBytes: Int { lock.withLock { $0.queuedBytes } }
  var audioSendAttempted: Bool { lock.withLock { $0.audioSendAttempted } }
  var lastAdmittedSeq: UInt64 { lock.withLock { $0.lastAdmittedSeq } }

  /// True ONLY when this transport has never admitted audio, has no pending commands (including
  /// 0-byte queued `.seal`), and has no in-flight send (Gate 3).
  var isUntouchedEmpty: Bool {
    lock.withLock { s in
      !s.hasEverAdmittedAudio && s.deque.isEmpty && !s.hasInFlightSend
    }
  }

  var hasEverAdmittedAudio: Bool {
    lock.withLock { $0.hasEverAdmittedAudio }
  }

  func markReady() {
    let cont = lock.withLock { s -> CheckedContinuation<Void, Never>? in
      guard !s.closed else { return nil }
      s.ready = true
      let c = s.writerContinuation
      s.writerContinuation = nil
      return c
    }
    cont?.resume()
  }

  func enqueueAudio(_ data: Data) -> EnqueueOutcome {
    guard !data.isEmpty else { return .ignored }
    let (outcome, cont, metricsTarget) = lock.withLock {
      s -> (EnqueueOutcome, CheckedContinuation<Void, Never>?, (LatencyMetrics, UInt64, UInt64)?) in
      guard !s.ending, !s.closed else { return (.ignored, nil, nil) }
      if data.count > s.maxBytes - s.queuedBytes {
        s.closed = true
        s.deque.removeAll()
        s.queuedBytes = 0
        let c = s.writerContinuation
        s.writerContinuation = nil
        return (.overflow, c, nil)
      }
      s.nextSeq &+= 1
      let seq = s.nextSeq
      s.lastAdmittedSeq = seq
      s.hasEverAdmittedAudio = true
      s.cyclesWithAudio.insert(s.cycle)
      s.queuedBytes += data.count
      s.deque.append(.audio(cycle: s.cycle, seq: seq, data: data))
      let shouldWake = s.ready && s.writerContinuation != nil
      let c = shouldWake ? s.writerContinuation : nil
      if shouldWake { s.writerContinuation = nil }
      let mTarget: (LatencyMetrics, UInt64, UInt64)? =
        s.metrics.flatMap { s.traceID > 0 ? ($0, s.traceID, seq) : nil }
      return (.accepted(seq: seq, shouldWakeWriter: shouldWake), c, mTarget)
    }
    if let (m, tid, seq) = metricsTarget {
      m.recordPcmAccepted(tid, seq: seq)
    }
    cont?.resume()
    return outcome
  }

  func enqueueSeal(sealID: UInt64 = 0) -> SealOutcome {
    let (outcome, cont) = lock.withLock { s -> (SealOutcome, CheckedContinuation<Void, Never>?) in
      guard !s.ending, !s.closed else { return (.ignored, nil) }
      s.ending = true
      let cycle = s.cycle
      let lastSeq = s.lastAdmittedSeq
      s.deque.append(.seal(cycle: cycle, lastSeq: lastSeq, sealID: sealID))
      let shouldWake = s.ready && s.writerContinuation != nil
      let c = shouldWake ? s.writerContinuation : nil
      if shouldWake { s.writerContinuation = nil }
      return (.accepted(cycle: cycle, lastSeq: lastSeq, shouldWakeWriter: shouldWake), c)
    }
    cont?.resume()
    return outcome
  }

  @discardableResult
  func resumeAudio() -> Int {
    let (newCycle, cont) = lock.withLock { s -> (Int, CheckedContinuation<Void, Never>?) in
      guard !s.closed else { return (s.cycle, nil) }
      s.cycle += 1
      s.ending = false
      s.endSent = false
      s.eosState = .open
      s.pendingCompletion = nil
      let c = s.ready ? s.writerContinuation : nil
      if c != nil { s.writerContinuation = nil }
      return (s.cycle, c)
    }
    cont?.resume()
    return newCycle
  }

  /// Atomically extracts un-attempted queued commands (preserving exact multi-cycle `audio` + `seal`
  /// order and open/ending state) ONLY if no audio was ever attempted on the wire, no EOS has been
  /// attempted for the current cycle, and no send is currently in flight (Gate 6).
  func extractUnattemptedPending() -> UnattemptedTransfer? {
    lock.withLock { s in
      guard !s.audioSendAttempted, (s.lastAttemptedEosCycle ?? -1) < s.cycle, !s.hasInFlightSend
      else { return nil }
      let items = s.deque.drainAll()
      let transfer = UnattemptedTransfer(
        commands: items,
        currentCycle: s.cycle,
        isEnding: s.ending,
        nextSeq: s.nextSeq,
        lastAdmittedSeq: s.lastAdmittedSeq
      )
      s.queuedBytes = 0
      return transfer
    }
  }

  /// Atomically imports an `UnattemptedTransfer` into a fresh replacement ingress preserving exact
  /// multi-cycle `audio` / `seal` boundaries, sequence numbers, and open cycle state (Gates 4 & 6).
  @discardableResult
  func importUnattemptedTransfer(
    _ transfer: UnattemptedTransfer,
    forceSealIfOpen: Bool,
    fallbackSealID: UInt64 = 0
  ) -> Bool {
    let (imported, cont) = lock.withLock { s -> (Bool, CheckedContinuation<Void, Never>?) in
      guard !s.closed, s.deque.isEmpty, !s.hasInFlightSend else { return (false, nil) }
      // Never construct an `ending == true` replacement without a queued `.seal` for its current
      // cycle (prevents zombie finalizing streams with no EOS or terminal watchdog, Gate 5/G6).
      if transfer.isEnding {
        let hasCurrentCycleSeal = transfer.commands.contains { cmd in
          if case .seal(let cycle, _, _) = cmd { return cycle == transfer.currentCycle }
          return false
        }
        guard hasCurrentCycleSeal else { return (false, nil) }
      }
      var totalBytes = 0
      var admittedAudio = false
      var importedCyclesWithAudio = Set<Int>()
      for cmd in transfer.commands {
        if case .audio(let cycle, _, let data) = cmd {
          totalBytes += data.count
          admittedAudio = true
          importedCyclesWithAudio.insert(cycle)
        }
      }
      guard totalBytes <= s.maxBytes else { return (false, nil) }
      for cmd in transfer.commands {
        s.deque.append(cmd)
      }
      s.queuedBytes = totalBytes
      s.hasEverAdmittedAudio = admittedAudio
      s.cyclesWithAudio = importedCyclesWithAudio
      s.cycle = transfer.currentCycle
      s.ending = transfer.isEnding
      s.nextSeq = transfer.nextSeq
      s.lastAdmittedSeq = transfer.lastAdmittedSeq
      s.endSent = false
      s.eosState = .open
      s.pendingCompletion = nil

      if forceSealIfOpen && !s.ending {
        s.ending = true
        s.deque.append(.seal(cycle: s.cycle, lastSeq: s.lastAdmittedSeq, sealID: fallbackSealID))
      }

      let c = (s.ready && !s.deque.isEmpty) ? s.writerContinuation : nil
      if c != nil { s.writerContinuation = nil }
      return (true, c)
    }
    cont?.resume()
    return imported
  }

  /// Atomically pops the next command for the single background writer and sets `audioSendAttempted`
  /// or `eosState = .inFlight` under the exact same lock (Gates 4, 5, 6).
  func popNextForWriter() -> WriterPop {
    let (pop, eosMetric) = lock.withLock { s -> (WriterPop, (LatencyMetrics, UInt64, UInt64)?) in
      if s.closed { return (.closed, nil) }
      guard s.ready else { return (.park, nil) }
      guard let cmd = s.deque.popFirst() else { return (.park, nil) }
      s.hasInFlightSend = true
      switch cmd {
      case .audio(let cycle, let seq, let data):
        // Permanently mark BEFORE invoking socket.send (Gate 6).
        s.audioSendAttempted = true
        return (.audio(epoch: s.epoch, cycle: cycle, seq: seq, data: data), nil)
      case .seal(let cycle, let lastSeq, let sealID):
        // Record EOS cycle attempt & in-flight state BEFORE invoking socket.send so neither
        // current-cycle post-EOS disconnects nor fast server replies can race, while allowing a
        // subsequent resumed cycle with unattempted audio to still fail over cleanly (Gates 5 & 6).
        s.lastAttemptedEosCycle = max(s.lastAttemptedEosCycle ?? -1, cycle)
        if cycle == s.cycle {
          s.eosState = .inFlight(cycle: cycle)
        }
        let hadAudioInCycle = s.cyclesWithAudio.contains(cycle)
        let metric: (LatencyMetrics, UInt64, UInt64)? =
          s.metrics.flatMap { s.traceID > 0 ? ($0, s.traceID, lastSeq) : nil }
        return (
          .seal(
            epoch: s.epoch, cycle: cycle, lastSeq: lastSeq, sealID: sealID,
            hadAudioInCycle: hadAudioInCycle),
          metric
        )
      }
    }
    if let (m, tid, lastSeq) = eosMetric {
      m.recordEosInFlight(tid, lastSeq: lastSeq)
    }
    return pop
  }

  func waitForWriterWork() async {
    await withCheckedContinuation { (cont: CheckedContinuation<Void, Never>) in
      let resumeImmediately = lock.withLock { s -> Bool in
        if s.closed || (s.ready && !s.deque.isEmpty) {
          return true
        }
        s.writerContinuation = cont
        return false
      }
      if resumeImmediately {
        cont.resume()
      }
    }
  }

  /// Reclaims reserved audio bytes guarded ONLY by `!closed && epoch` — never skipped on `cycle`
  /// increment during `resumeAudio()` (Gate 4).
  func finishAudioSend(byteCount: Int, epoch: UInt64) {
    let firstFrameMetric = lock.withLock { s -> (LatencyMetrics, UInt64)? in
      guard !s.closed, s.epoch == epoch else { return nil }
      s.hasInFlightSend = false
      s.queuedBytes = max(0, s.queuedBytes - byteCount)
      if !s.firstAudioFrameSent {
        s.firstAudioFrameSent = true
        if let m = s.metrics, s.traceID > 0 { return (m, s.traceID) }
      }
      return nil
    }
    if let (m, tid) = firstFrameMetric {
      m.recordFirstFrameSent(tid)
    }
  }

  /// Step 1 of causal EOS publication (called on background writer immediately after `socket.send`
  /// succeeds): records wire transmission for `sealID` and transitions `.inFlight(cycle)` ->
  /// `.wireSentAwaitingPublish(cycle)`. Completions arriving before MainActor finishes `onEndSent()`
  /// remain stashed (Gate 5).
  func markSealWireSent(cycle: Int, epoch: UInt64, sealID: UInt64 = 0) -> Bool {
    let (shouldPublish, eosMetric) = lock.withLock { s -> (Bool, (LatencyMetrics, UInt64)?) in
      guard !s.closed, s.epoch == epoch else { return (false, nil) }
      s.hasInFlightSend = false
      if sealID > 0 {
        s.wireSentSealIDs.insert(sealID)
      }
      let metric: (LatencyMetrics, UInt64)? =
        s.metrics.flatMap { s.traceID > 0 ? ($0, s.traceID) : nil }
      guard cycle == s.cycle else { return (false, metric) }
      s.eosState = .wireSentAwaitingPublish(cycle: cycle)
      return (true, metric)
    }
    if let (m, tid) = eosMetric {
      m.recordEosSent(tid)
    }
    return shouldPublish
  }

  /// Step 2 of causal EOS publication (called on MainActor right before `onEndSent()`): sets
  /// `endSent = true` and `lastPublishedSealID = sealID` while keeping
  /// `eosState = .wireSentAwaitingPublish(cycle)` so no background completion can overtake `onEndSent()`.
  func beginMainSealPublish(cycle: Int, epoch: UInt64, sealID: UInt64 = 0) -> Bool {
    lock.withLock { s in
      guard !s.closed, s.epoch == epoch, cycle == s.cycle,
        s.eosState == .wireSentAwaitingPublish(cycle: cycle)
      else { return false }
      s.endSent = true
      s.lastPublishedSealID = sealID
      return true
    }
  }

  /// Step 3 of causal EOS publication (called on MainActor immediately after `onEndSent()` returns):
  /// re-verifies `cycle` (rejecting any completion if `onEndSent` reentrantly called `resumeAudio()`),
  /// transitions to `.published(cycle)`, and pops any stashed completion.
  func completeMainSealPublish(cycle: Int, epoch: UInt64) -> (cycle: Int, correlated: Bool)? {
    lock.withLock { s in
      guard !s.closed, s.epoch == epoch, cycle == s.cycle,
        s.eosState == .wireSentAwaitingPublish(cycle: cycle)
      else { return nil }
      s.eosState = .published(cycle: cycle)
      let stashed = s.pendingCompletion
      s.pendingCompletion = nil
      return stashed
    }
  }

  /// Convenience combined seal finish (for unit tests invoking ingress directly).
  func finishSealSend(cycle: Int, epoch: UInt64) -> (
    shouldNotifyEndSent: Bool, stashedCompletion: (cycle: Int, correlated: Bool)?
  ) {
    guard markSealWireSent(cycle: cycle, epoch: epoch),
      beginMainSealPublish(cycle: cycle, epoch: epoch)
    else { return (false, nil) }
    let stashed = completeMainSealPublish(cycle: cycle, epoch: epoch)
    return (true, stashed)
  }

  /// Evaluates a server completion signal against the causal EOS state (Gate 5):
  /// - `.published(currentCycle)` → publish immediately (onEndSent has ALREADY executed!)
  /// - `.inFlight(currentCycle)` or `.wireSentAwaitingPublish(currentCycle)` → stash until
  ///   MainActor finishes `onEndSent()` and calls `completeMainSealPublish`!
  /// - `.open` or mismatched `expectedCycle` → ignore
  func handleServerCompletion(correlated: Bool, expectedCycle: Int? = nil) -> (
    publishNow: Bool, cycle: Int
  ) {
    lock.withLock { s in
      guard !s.closed else { return (false, s.cycle) }
      if let expectedCycle, expectedCycle != s.cycle {
        return (false, s.cycle)
      }
      switch s.eosState {
      case .published(let c) where c == s.cycle:
        return (true, c)
      case .inFlight(let c) where c == s.cycle,
        .wireSentAwaitingPublish(let c) where c == s.cycle:
        // Upgrade stashed correlation if a stronger correlated signal arrives while awaiting publish.
        if let existing = s.pendingCompletion, existing.cycle == c {
          s.pendingCompletion = (c, existing.correlated || correlated)
        } else {
          s.pendingCompletion = (c, correlated)
        }
        return (false, c)
      default:
        return (false, s.cycle)
      }
    }
  }

  func close() {
    let cont = lock.withLock { s -> CheckedContinuation<Void, Never>? in
      s.closed = true
      s.hasInFlightSend = false
      s.deque.removeAll()
      s.queuedBytes = 0
      s.pendingCompletion = nil
      let c = s.writerContinuation
      s.writerContinuation = nil
      return c
    }
    cont?.resume()
  }
}

@MainActor
protocol LiveTranscriber: AnyObject, Sendable {
  var provider: TranscriberProvider { get }
  var sampleRate: Double { get }
  var ready: Bool { get }
  var ending: Bool { get }
  var endSent: Bool { get }
  var lastPublishedSealID: UInt64 { get }
  var closed: Bool { get }
  var audioSendAttempted: Bool { get }
  var isUntouchedEmpty: Bool { get }
  var hasEverAdmittedAudio: Bool { get }
  /// True when the server protocol has explicitly committed item(s) or unacknowledged commits
  /// still awaiting final transcription (gates short 180/220 ms settle timers in `DictationEngine`).
  var hasPendingCommittedItems: Bool { get }
  var lastFailure: TranscriberFailure? { get }
  var ingressSink: (any AudioIngressSink)? { get }
  var onEndSent: () -> Void { get set }
  var onEvent: (TranscriberEvent) -> Void { get set }

  func run(key: String) async
  func appendAudio(_ data: Data)
  func finish()
  func finish(sealID: UInt64)
  func hasWireSentEOS(forSealID sealID: UInt64) -> Bool
  func resumeAudio()
  func extractUnattemptedPending() -> UnattemptedTransfer?
  @discardableResult
  func importUnattemptedTransfer(_ transfer: UnattemptedTransfer, forceSealIfOpen: Bool) -> Bool
  @discardableResult
  func importUnattemptedTransfer(
    _ transfer: UnattemptedTransfer,
    forceSealIfOpen: Bool,
    fallbackSealID: UInt64
  ) -> Bool
  func attachMetrics(_ metrics: LatencyMetrics?, traceID: UInt64)
  func close()
}

@MainActor
private enum LegacyTranscriberSealStore {
  // Strictly identity-keyed weak table so distinct NSObject conformers with equal `isEqual:`/`hash`
  // NEVER collide on their stored `sealID`.
  private static let table = NSMapTable<AnyObject, NSNumber>(
    keyOptions: [.weakMemory, .objectPointerPersonality],
    valueOptions: .strongMemory
  )

  static func recordSealID(_ sealID: UInt64, for client: AnyObject) {
    table.setObject(NSNumber(value: sealID), forKey: client)
  }

  static func sealID(for client: AnyObject) -> UInt64 {
    table.object(forKey: client)?.uint64Value ?? 0
  }
}

extension LiveTranscriber {
  var lastPublishedSealID: UInt64 {
    endSent ? LegacyTranscriberSealStore.sealID(for: self) : 0
  }
  var audioSendAttempted: Bool { false }
  var isUntouchedEmpty: Bool { !ending && !endSent }
  var hasEverAdmittedAudio: Bool { false }
  var hasPendingCommittedItems: Bool { false }
  var lastFailure: TranscriberFailure? { nil }
  var ingressSink: (any AudioIngressSink)? { nil }
  func finish(sealID: UInt64) {
    LegacyTranscriberSealStore.recordSealID(sealID, for: self)
    finish()
  }
  func hasWireSentEOS(forSealID sealID: UInt64) -> Bool {
    guard endSent else { return false }
    return sealID == 0 || LegacyTranscriberSealStore.sealID(for: self) == sealID
  }
  func extractUnattemptedPending() -> UnattemptedTransfer? { nil }
  @discardableResult
  func importUnattemptedTransfer(_ transfer: UnattemptedTransfer, forceSealIfOpen: Bool) -> Bool {
    false
  }
  @discardableResult
  func importUnattemptedTransfer(
    _ transfer: UnattemptedTransfer,
    forceSealIfOpen: Bool,
    fallbackSealID: UInt64
  ) -> Bool {
    importUnattemptedTransfer(transfer, forceSealIfOpen: forceSealIfOpen)
  }
  func attachMetrics(_ metrics: LatencyMetrics?, traceID: UInt64) {}
}

enum TranscriberFactory {
  @MainActor
  static func make(
    provider: TranscriberProvider,
    model: String,
    endpoint: URL? = nil,
    transport: @escaping WebSocketTransport = TranscriberTransport.defaultTransport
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
