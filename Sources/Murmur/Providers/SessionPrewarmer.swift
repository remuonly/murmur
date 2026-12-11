import Foundation
import Network

/// Opt-in, single-shot post-dictation warm candidate manager (Gates 1 & 6).
/// - Default disabled (`config.prewarm == false`); zero background connects on app launch,
///   cancel, teardown, config edit, or sleep/wake.
/// - Single-owner atomic state machine (`warming -> ready -> leased -> closed`) keyed by
///   monotonic `candidateID`. Once leased, close authority transfers exclusively to the caller.
/// - Triggered at most once per genuinely succeeded `dictationID`, 45s TTL with ZERO auto-refill.
@MainActor
final class SessionPrewarmer {
  enum CandidateState: Equatable, Sendable {
    case warming
    case ready
    case leased
    case closed
  }

  private final class Candidate {
    let id: UInt64
    let key: PrewarmKey
    let client: any LiveTranscriber
    let createdAt: Date
    let runTask: Task<Void, Never>
    var ttlWork: DispatchWorkItem?
    var state: CandidateState = .warming

    init(
      id: UInt64,
      key: PrewarmKey,
      client: any LiveTranscriber,
      createdAt: Date,
      runTask: Task<Void, Never>
    ) {
      self.id = id
      self.key = key
      self.client = client
      self.createdAt = createdAt
      self.runTask = runTask
    }
  }

  typealias ClientBuilder = @MainActor (SessionConfigSnapshot) -> any LiveTranscriber

  static let defaultTTL: TimeInterval = 45.0

  private let ttl: TimeInterval
  private let builder: ClientBuilder
  private var nextCandidateID: UInt64 = 0
  private var standby: Candidate?
  private var rotationCandidate: Candidate?
  private var lastPrewarmedDictationID: UInt64 = 0
  private var lastRotationAttemptKey: (dictationID: UInt64, segmentIndex: Int)?
  private var backoffUntil: Date = .distantPast
  private var pathMonitor: NWPathMonitor?
  private var lastPathSignature: String?
  private let monitorQueue = DispatchQueue(label: "com.murmur.prewarm.net", qos: .utility)

  /// Test-visible count of warm candidates created.
  private(set) var warmCreatedCount = 0

  var hasReadyStandby: Bool {
    guard let standby else { return false }
    return standby.state == .ready && !standby.client.closed
  }

  var hasReadyRotationCandidate: Bool {
    guard let rotationCandidate else { return false }
    return rotationCandidate.state == .ready && !rotationCandidate.client.closed
  }

  init(
    ttl: TimeInterval = SessionPrewarmer.defaultTTL,
    startNetworkMonitor: Bool = true,
    builder: @escaping ClientBuilder = { snapshot in
      TranscriberFactory.make(
        provider: snapshot.provider,
        model: snapshot.model,
        endpoint: snapshot.endpoint
      )
    }
  ) {
    self.ttl = ttl
    self.builder = builder
    if startNetworkMonitor {
      let monitor = NWPathMonitor()
      monitor.pathUpdateHandler = { [weak self] path in
        let ifaceNames = path.availableInterfaces.map(\.name).sorted().joined(separator: ",")
        let sig = "\(path.status)|\(ifaceNames)|\(path.isExpensive)|\(path.isConstrained)"
        Task { @MainActor [weak self] in
          guard let self else { return }
          if let previous = self.lastPathSignature, previous != sig {
            self.invalidateAll()
          }
          self.lastPathSignature = sig
        }
      }
      monitor.start(queue: monitorQueue)
      self.pathMonitor = monitor
    }
  }

  func recordFailure(_ failure: TranscriberFailure, now: Date = Date()) {
    switch failure {
    case .rateLimited(let retryAfter):
      let delay = max(30.0, retryAfter ?? 60.0)
      backoffUntil = max(backoffUntil, now.addingTimeInterval(delay))
      invalidateAll()
    case .quota, .auth:
      backoffUntil = max(backoffUntil, now.addingTimeInterval(300.0))
      invalidateAll()
    default:
      break
    }
  }

  /// Schedules at most one single-shot standby candidate for a genuinely succeeded dictationID.
  /// Strictly gated by `snapshot.prewarmEnabled`, `snapshot.isDedicatedTranscribeModel`, valid key,
  /// deduplicated per `dictationID`, and zero auto-refill on expiry.
  @discardableResult
  func warmOnceAfterSuccess(
    dictationID: UInt64,
    snapshot: SessionConfigSnapshot,
    now: Date = Date()
  ) -> Bool {
    guard snapshot.prewarmEnabled,
      snapshot.isDedicatedTranscribeModel,
      !snapshot.apiKey.isEmpty,
      dictationID > 0,
      dictationID != lastPrewarmedDictationID,
      now >= backoffUntil
    else { return false }

    lastPrewarmedDictationID = dictationID
    evictStandby()
    standby = makeCandidate(snapshot: snapshot, now: now, isRotation: false)
    return true
  }

  /// Starts AT MOST ONE single-shot warm-ahead candidate per `(dictationID, segmentIndex)` during
  /// an active >= 48s hands-free Gemini rotation, respecting the user's opt-in `prewarmEnabled`
  /// toggle and dedicated transcribe model eligibility (Gate 6).
  @discardableResult
  func warmRotationCandidate(
    dictationID: UInt64,
    segmentIndex: Int,
    snapshot: SessionConfigSnapshot,
    now: Date = Date()
  ) -> Bool {
    guard snapshot.prewarmEnabled,
      snapshot.isDedicatedTranscribeModel,
      snapshot.provider == .gemini,
      !snapshot.apiKey.isEmpty,
      dictationID > 0,
      now >= backoffUntil
    else { return false }

    if let last = lastRotationAttemptKey,
      last.dictationID == dictationID && last.segmentIndex == segmentIndex
    {
      return false
    }
    lastRotationAttemptKey = (dictationID, segmentIndex)
    evictRotationCandidate()
    rotationCandidate = makeCandidate(snapshot: snapshot, now: now, isRotation: true)
    return true
  }

  /// Atomically leases the standby candidate if it matches `snapshot.prewarmKey` and is alive
  /// within TTL, transferring exclusive ownership and revoking the pool's close authority.
  func acquireStandby(for snapshot: SessionConfigSnapshot, now: Date = Date()) -> (
    client: any LiveTranscriber, wasReady: Bool
  )? {
    guard let cand = standby else { return nil }
    guard snapshot.prewarmEnabled,
      cand.key == snapshot.prewarmKey,
      cand.state == .warming || cand.state == .ready,
      !cand.client.closed,
      !cand.client.ending,
      now.timeIntervalSince(cand.createdAt) < ttl
    else {
      evictStandby()
      return nil
    }
    let wasReady = (cand.state == .ready && cand.client.ready)
    cand.state = .leased
    cand.ttlWork?.cancel()
    cand.ttlWork = nil
    standby = nil
    // Detach prewarmer callbacks before transferring ownership to caller.
    cand.client.onEvent = { _ in }
    cand.client.onEndSent = {}
    if let gem = cand.client as? GeminiTranscriber {
      gem.onGoAway = nil
    }
    return (cand.client, wasReady)
  }

  /// Atomically leases the hands-free rotation candidate (whether `.ready` or `.warming`) when it
  /// matches `snapshot.prewarmKey` and is alive within TTL, or evicts any stale/mismatched
  /// candidate so two connections never coexist for the same rotation (Gate 6).
  func acquireRotationCandidate(for snapshot: SessionConfigSnapshot, now: Date = Date())
    -> (client: any LiveTranscriber, wasReady: Bool)?
  {
    guard let cand = rotationCandidate else { return nil }
    guard snapshot.prewarmEnabled,
      cand.key == snapshot.prewarmKey,
      cand.state == .ready || cand.state == .warming,
      !cand.client.closed,
      !cand.client.ending,
      now.timeIntervalSince(cand.createdAt) < ttl
    else {
      evictRotationCandidate()
      return nil
    }
    let wasReady = (cand.state == .ready && cand.client.ready)
    cand.state = .leased
    cand.ttlWork?.cancel()
    cand.ttlWork = nil
    rotationCandidate = nil
    cand.client.onEvent = { _ in }
    cand.client.onEndSent = {}
    if let gem = cand.client as? GeminiTranscriber {
      gem.onGoAway = nil
    }
    return (cand.client, wasReady)
  }

  func invalidateAll() {
    evictStandby()
    evictRotationCandidate()
  }

  func invalidateRotationCandidate() {
    evictRotationCandidate()
  }

  func shutdown() {
    pathMonitor?.cancel()
    pathMonitor = nil
    invalidateAll()
  }

  private func makeCandidate(snapshot: SessionConfigSnapshot, now: Date, isRotation: Bool)
    -> Candidate
  {
    nextCandidateID &+= 1
    let cid = nextCandidateID
    warmCreatedCount += 1

    let client = builder(snapshot)
    let apiKey = snapshot.apiKey
    let runTask = Task { @MainActor [weak self] in
      await client.run(key: apiKey)
      self?.handleCandidateClosed(id: cid, isRotation: isRotation)
    }

    let cand = Candidate(
      id: cid,
      key: snapshot.prewarmKey,
      client: client,
      createdAt: now,
      runTask: runTask
    )

    client.onEvent = { [weak self] event in
      guard let self else { return }
      switch event {
      case .ready:
        self.handleCandidateReady(id: cid, isRotation: isRotation)
      case .error:
        if let failure = client.lastFailure {
          self.recordFailure(failure)
        }
        self.handleCandidateClosed(id: cid, isRotation: isRotation)
      case .transcript, .completed:
        break
      }
    }
    if let gem = client as? GeminiTranscriber {
      gem.onGoAway = { [weak self] in
        self?.handleCandidateClosed(id: cid, isRotation: isRotation)
      }
    }

    let expiry = DispatchWorkItem { [weak self] in
      MainActor.assumeIsolated {
        self?.handleCandidateExpired(id: cid, isRotation: isRotation)
      }
    }
    cand.ttlWork = expiry
    DispatchQueue.main.asyncAfter(deadline: .now() + ttl, execute: expiry)
    return cand
  }

  private func handleCandidateReady(id: UInt64, isRotation: Bool) {
    let target = isRotation ? rotationCandidate : standby
    guard let target, target.id == id, target.state == .warming else { return }
    target.state = .ready
  }

  private func handleCandidateExpired(id: UInt64, isRotation: Bool) {
    let target = isRotation ? rotationCandidate : standby
    guard let target, target.id == id, target.state == .warming || target.state == .ready else {
      return
    }
    // Single-shot TTL expiry: close cleanly with ZERO auto-refill.
    closeAndClear(target, isRotation: isRotation)
  }

  private func handleCandidateClosed(id: UInt64, isRotation: Bool) {
    let target = isRotation ? rotationCandidate : standby
    guard let target, target.id == id, target.state != .leased else { return }
    closeAndClear(target, isRotation: isRotation)
  }

  private func evictStandby() {
    guard let cand = standby else { return }
    closeAndClear(cand, isRotation: false)
  }

  private func evictRotationCandidate() {
    guard let cand = rotationCandidate else { return }
    closeAndClear(cand, isRotation: true)
  }

  private func closeAndClear(_ cand: Candidate, isRotation: Bool) {
    guard cand.state != .leased else { return }
    cand.state = .closed
    cand.ttlWork?.cancel()
    cand.ttlWork = nil
    cand.client.onEvent = { _ in }
    cand.client.onEndSent = {}
    if let gem = cand.client as? GeminiTranscriber {
      gem.onGoAway = nil
    }
    cand.client.close()
    if isRotation {
      if rotationCandidate?.id == cand.id { rotationCandidate = nil }
    } else {
      if standby?.id == cand.id { standby = nil }
    }
  }
}
