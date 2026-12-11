import Foundation
import os

struct LatencySnapshot: Sendable, Equatable {
  let traceID: UInt64
  let provider: TranscriberProvider
  let warmHit: Bool
  let retriedBeforeSend: Bool
  let deliveryPath: String

  var fnEdgeToEffectStartMs: Double?
  var fnEdgeToNetworkStartMs: Double?
  var fnEdgeToAudioStartDoneMs: Double?
  var fnEdgeToFirstDeviceSampleMs: Double?
  var fnEdgeToFirstPcmAcceptedMs: Double?
  var fnEdgeToTransportReadyMs: Double?
  var fnEdgeToFirstFrameSentMs: Double?
  var releaseToSealRequestedMs: Double?
  var releaseToAudioIOStoppedMs: Double?
  var releaseToEosInFlightMs: Double?
  var releaseToEosSentMs: Double?
  var releaseToFirstTranscriptMs: Double?
  var releaseToFinalTranscriptMs: Double?
  var releaseToCompletedMs: Double?
  var releaseToDeliveryStartMs: Double?
  var releaseToPasteDispatchedMs: Double?
  var releaseToVerifyCompleteMs: Double?
  var releaseToClipboardRestoredMs: Double?
  var deliveredTapFrameLengths: [Int] = []
  var lastSampleSeq: UInt64 = 0
}

struct LatencyTrace: Sendable {
  let traceID: UInt64
  let provider: TranscriberProvider
  let warmHit: Bool
  var retriedBeforeSend: Bool = false
  var deliveryPath: String = "unknown"

  let fnEdge: ContinuousClock.Instant
  var effectStart: ContinuousClock.Instant?
  var networkStart: ContinuousClock.Instant?
  var audioStartDone: ContinuousClock.Instant?
  var firstDeviceSample: ContinuousClock.Instant?
  var firstPcmAccepted: ContinuousClock.Instant?
  var transportReady: ContinuousClock.Instant?
  var firstFrameSent: ContinuousClock.Instant?
  var fnRelease: ContinuousClock.Instant?
  var sealRequested: ContinuousClock.Instant?
  var audioIOStopped: ContinuousClock.Instant?
  var eosInFlight: ContinuousClock.Instant?
  var eosSent: ContinuousClock.Instant?
  var firstTranscript: ContinuousClock.Instant?
  var finalTranscript: ContinuousClock.Instant?
  var completedEvent: ContinuousClock.Instant?
  var deliveryStarted: ContinuousClock.Instant?
  var pasteDispatched: ContinuousClock.Instant?
  var verifyComplete: ContinuousClock.Instant?
  var clipboardRestored: ContinuousClock.Instant?
  var deliveredTapFrameLengths: [Int] = []
  var lastSampleSeq: UInt64 = 0

  init(
    traceID: UInt64,
    provider: TranscriberProvider,
    warmHit: Bool,
    fnEdge: ContinuousClock.Instant = .now
  ) {
    self.traceID = traceID
    self.provider = provider
    self.warmHit = warmHit
    self.fnEdge = fnEdge
  }

  private static func millis(
    from start: ContinuousClock.Instant?, to end: ContinuousClock.Instant?
  ) -> Double? {
    guard let start, let end else { return nil }
    let d = start.duration(to: end)
    return Double(d.components.seconds) * 1_000.0
      + Double(d.components.attoseconds) / 1_000_000_000_000_000.0
  }

  func snapshot() -> LatencySnapshot {
    let releaseBase = fnRelease ?? sealRequested
    var snap = LatencySnapshot(
      traceID: traceID,
      provider: provider,
      warmHit: warmHit,
      retriedBeforeSend: retriedBeforeSend,
      deliveryPath: deliveryPath
    )
    snap.fnEdgeToEffectStartMs = Self.millis(from: fnEdge, to: effectStart)
    snap.fnEdgeToNetworkStartMs = Self.millis(from: fnEdge, to: networkStart)
    snap.fnEdgeToAudioStartDoneMs = Self.millis(from: fnEdge, to: audioStartDone)
    snap.fnEdgeToFirstDeviceSampleMs = Self.millis(from: fnEdge, to: firstDeviceSample)
    snap.fnEdgeToFirstPcmAcceptedMs = Self.millis(from: fnEdge, to: firstPcmAccepted)
    snap.fnEdgeToTransportReadyMs = Self.millis(from: fnEdge, to: transportReady)
    snap.fnEdgeToFirstFrameSentMs = Self.millis(from: fnEdge, to: firstFrameSent)
    snap.releaseToSealRequestedMs = Self.millis(from: releaseBase, to: sealRequested)
    snap.releaseToAudioIOStoppedMs = Self.millis(from: releaseBase, to: audioIOStopped)
    snap.releaseToEosInFlightMs = Self.millis(from: releaseBase, to: eosInFlight)
    snap.releaseToEosSentMs = Self.millis(from: releaseBase, to: eosSent)
    snap.releaseToFirstTranscriptMs = Self.millis(from: releaseBase, to: firstTranscript)
    snap.releaseToFinalTranscriptMs = Self.millis(from: releaseBase, to: finalTranscript)
    snap.releaseToCompletedMs = Self.millis(from: releaseBase, to: completedEvent)
    snap.releaseToDeliveryStartMs = Self.millis(from: releaseBase, to: deliveryStarted)
    snap.releaseToPasteDispatchedMs = Self.millis(from: releaseBase, to: pasteDispatched)
    snap.releaseToVerifyCompleteMs = Self.millis(from: releaseBase, to: verifyComplete)
    snap.releaseToClipboardRestoredMs = Self.millis(from: releaseBase, to: clipboardRestored)
    snap.deliveredTapFrameLengths = deliveredTapFrameLengths
    snap.lastSampleSeq = lastSampleSeq
    return snap
  }
}

struct PercentileStats: Sendable, Equatable {
  let count: Int
  let min: Double
  let p50: Double
  let p95: Double
  let p99: Double
  let max: Double

  static func compute(_ samples: [Double]) -> PercentileStats? {
    guard !samples.isEmpty else { return nil }
    let sorted = samples.sorted()
    func percentile(_ p: Double) -> Double {
      if sorted.count == 1 { return sorted[0] }
      let idx = p * Double(sorted.count - 1)
      let lo = Int(floor(idx))
      let hi = Int(ceil(idx))
      if lo == hi { return sorted[lo] }
      let frac = idx - Double(lo)
      return sorted[lo] * (1 - frac) + sorted[hi] * frac
    }
    return PercentileStats(
      count: sorted.count,
      min: sorted[0],
      p50: percentile(0.50),
      p95: percentile(0.95),
      p99: percentile(0.99),
      max: sorted[sorted.count - 1]
    )
  }
}

/// Zero-disk-I/O monotonic telemetry collector backed by `OSSignposter` and a bounded in-memory ring.
final class LatencyMetrics: Sendable {
  static let shared = LatencyMetrics()

  private let signposter = OSSignposter(subsystem: "com.murmur.app", category: "latency")
  private let perfLogEnabled: Bool

  private struct State {
    var nextTraceID: UInt64 = 0
    var active: LatencyTrace?
    var ring: [LatencySnapshot] = []
    let capacity: Int = 64
  }

  private let state = OSAllocatedUnfairLock(initialState: State())

  init(perfLogEnabled: Bool = ProcessInfo.processInfo.environment["MURMUR_PERF_LOG"] == "1") {
    self.perfLogEnabled = perfLogEnabled
  }

  @discardableResult
  func beginTrace(
    provider: TranscriberProvider,
    warmHit: Bool,
    fnEdge: ContinuousClock.Instant = .now
  ) -> UInt64 {
    let id = state.withLock { s -> UInt64 in
      s.nextTraceID &+= 1
      let traceID = s.nextTraceID
      s.active = LatencyTrace(traceID: traceID, provider: provider, warmHit: warmHit, fnEdge: fnEdge)
      return traceID
    }
    signposter.emitEvent("dictation_begin", "\(id, privacy: .public)")
    return id
  }

  func update(_ traceID: UInt64, _ mutate: @Sendable (inout LatencyTrace) -> Void) {
    state.withLock { s in
      guard var active = s.active, active.traceID == traceID else { return }
      mutate(&active)
      s.active = active
    }
  }

  func recordTapFrame(_ traceID: UInt64, frameLength: Int) {
    state.withLock { s in
      guard var active = s.active, active.traceID == traceID else { return }
      if active.firstDeviceSample == nil {
        active.firstDeviceSample = .now
      }
      if active.deliveredTapFrameLengths.count < 8 {
        active.deliveredTapFrameLengths.append(frameLength)
      }
      s.active = active
    }
  }

  func recordNetworkStart(_ traceID: UInt64) {
    state.withLock { s in
      guard var active = s.active, active.traceID == traceID else { return }
      if active.networkStart == nil {
        active.networkStart = .now
      }
      s.active = active
    }
  }

  func recordPcmAccepted(_ traceID: UInt64, seq: UInt64) {
    state.withLock { s in
      guard var active = s.active, active.traceID == traceID else { return }
      if active.firstPcmAccepted == nil {
        active.firstPcmAccepted = .now
      }
      if seq > active.lastSampleSeq {
        active.lastSampleSeq = seq
      }
      s.active = active
    }
  }

  func recordFirstFrameSent(_ traceID: UInt64) {
    state.withLock { s in
      guard var active = s.active, active.traceID == traceID else { return }
      if active.firstFrameSent == nil {
        active.firstFrameSent = .now
      }
      s.active = active
    }
  }

  func recordEosInFlight(_ traceID: UInt64, lastSeq: UInt64) {
    state.withLock { s in
      guard var active = s.active, active.traceID == traceID else { return }
      active.eosInFlight = .now
      if lastSeq > active.lastSampleSeq {
        active.lastSampleSeq = lastSeq
      }
      s.active = active
    }
  }

  func recordEosSent(_ traceID: UInt64) {
    state.withLock { s in
      guard var active = s.active, active.traceID == traceID else { return }
      active.eosSent = .now
      s.active = active
    }
  }

  @discardableResult
  func finishTrace(_ traceID: UInt64, deliveryPath: String) -> LatencySnapshot? {
    let snap = state.withLock { s -> LatencySnapshot? in
      guard var active = s.active, active.traceID == traceID else { return nil }
      active.deliveryPath = deliveryPath
      let snapshot = active.snapshot()
      s.active = nil
      if s.ring.count >= s.capacity {
        s.ring.removeFirst()
      }
      s.ring.append(snapshot)
      return snapshot
    }
    if let snap {
      signposter.emitEvent("dictation_end", "\(snap.traceID, privacy: .public)")
      if perfLogEnabled {
        let ready = snap.fnEdgeToTransportReadyMs.map { String(format: "%.1fms", $0) } ?? "-"
        let eos = snap.releaseToEosSentMs.map { String(format: "%.1fms", $0) } ?? "-"
        let paste = snap.releaseToPasteDispatchedMs.map { String(format: "%.1fms", $0) } ?? "-"
        let restore = snap.releaseToClipboardRestoredMs.map { String(format: "%.1fms", $0) } ?? "-"
        MurmurLog.info(
          "[PERF] trace=\(snap.traceID) provider=\(snap.provider.rawValue) warm=\(snap.warmHit) path=\(snap.deliveryPath) ready=\(ready) eos=\(eos) paste=\(paste) restore=\(restore)"
        )
      }
    }
    return snap
  }

  func recentSnapshots() -> [LatencySnapshot] {
    state.withLock { $0.ring }
  }

  func clear() {
    state.withLock { s in
      s.active = nil
      s.ring.removeAll()
    }
  }
}
