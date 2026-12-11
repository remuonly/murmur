import AppKit

enum GlobeKeySetting: Equatable, Sendable {
  case doNothing
  case systemAssigned(Int)

  var isClean: Bool {
    if case .doNothing = self { return true }
    return false
  }

  static func current() -> GlobeKeySetting {
    let raw = UserDefaults(suiteName: "com.apple.HIToolbox")?.object(forKey: "AppleFnUsageType")
    let value = (raw as? Int) ?? 0
    return value == 0 ? .doNothing : .systemAssigned(value)
  }
}

// MARK: - Zero-Allocation Synchronous Hotkey Reducer (Gate 7)

enum HotkeyLogicalPhase: Equatable, Sendable {
  case idle
  case pendingBegin(pressID: UInt64, resume: Bool)
  case listening
  case finalizing
  case delivering
  case awaitingCopy
  case feedback
  case empty
  case notice

  var isCancellableWithEsc: Bool {
    switch self {
    case .pendingBegin, .listening, .finalizing, .awaitingCopy:
      return true
    default:
      return false
    }
  }

  init(enginePhase: DictationPhase) {
    switch enginePhase {
    case .idle: self = .idle
    case .listening: self = .listening
    case .finalizing: self = .finalizing
    case .delivering: self = .delivering
    case .awaitingCopy: self = .awaitingCopy
    case .feedback: self = .feedback
    case .empty: self = .empty
    case .notice: self = .notice
    }
  }
}

enum HotkeyInput: Equatable, Sendable {
  case flagsChanged(keyCode: UInt16, fnDown: Bool, hasOtherModifiers: Bool, timestamp: TimeInterval)
  case keyDown(keyCode: UInt16, timestamp: TimeInterval)
  case systemDefined(subtype: Int16, timestamp: TimeInterval)
  case tapInterrupted
}

enum HotkeyEffect: Equatable, Sendable {
  case begin(
    pressID: UInt64,
    abortEpoch: UInt64,
    resume: Bool,
    pressCredential: PressFocusCredential,
    fnEdge: ContinuousClock.Instant
  )
  case lockHandsFree(pressID: UInt64, abortEpoch: UInt64)
  case finish(
    pressID: UInt64,
    abortEpoch: UInt64,
    frozenClipboardBaseline: Int?,
    baselineUnavailable: Bool,
    fnRelease: ContinuousClock.Instant
  )
  case cancel(abortEpoch: UInt64, playSound: Bool)
  case invalidatePress(
    pressID: UInt64,
    abortEpoch: UInt64,
    interrupted: Bool,
    restoreClosingCount: Int?,
    frozenClipboardBaseline: Int?,
    baselineUnavailable: Bool
  )

  var abortEpoch: UInt64 {
    switch self {
    case .begin(_, let e, _, _, _),
      .lockHandsFree(_, let e),
      .finish(_, let e, _, _, _),
      .cancel(let e, _),
      .invalidatePress(_, let e, _, _, _, _):
      return e
    }
  }

  var pressID: UInt64? {
    switch self {
    case .begin(let p, _, _, _, _),
      .lockHandsFree(let p, _),
      .finish(let p, _, _, _, _),
      .invalidatePress(let p, _, _, _, _, _):
      return p
    case .cancel:
      return nil
    }
  }
}

struct HotkeyReduceResult: Equatable, Sendable {
  let shouldConsume: Bool
  let effects: [HotkeyEffect]
}

/// Pure, synchronous, lock-free gesture reducer running on the main RunLoop (`@MainActor`).
/// Performs ZERO IPC (no `NSPasteboard`, no `AXUIElement`, no `AVAudioEngine`, no `NSPanel`) so
/// `CGEventTap` returns in microseconds while maintaining strict gesture/Esc/baseline ordering (Gate 7).
@MainActor
final class HotkeyReducer {
  private(set) var logicalPhase: HotkeyLogicalPhase = .idle
  private(set) var logicalHandsFree: Bool = false
  private(set) var fnPhysicallyDown: Bool = false
  private(set) var pressedAt: TimeInterval?
  private(set) var stopOnRelease: Bool = false
  private(set) var resumedClosingCount: Int?
  private(set) var pressID: UInt64 = 0
  private var activePressID: UInt64 = 0
  /// Increments ONLY on explicit `Esc` cancel, fresh-press `Fn+Arrow` cancel, or admission failure
  /// rollback — NEVER on a subsequent `Fn` resume press, so a queued mandatory `.finish` seal
  /// from an earlier press is ALWAYS executed in FIFO order before `.begin(resume: true)` (Gate 7).
  private(set) var abortEpoch: UInt64 = 0
  /// Specific `pressID`s cancelled by a resume-combo `Fn+Arrow` without aborting an earlier press's
  /// queued `.finish` seal.
  private var cancelledPressIDs = Set<UInt64>()
  /// Synchronously set `true` the instant `Esc` is consumed in `CGEventTap` so any pending
  /// observation/delivery callback aborts BEFORE touching clipboard or posting Cmd+V (Gate 7/G2).
  private(set) var turnRevokedByEsc: Bool = false

  /// In-process clipboard baseline updated strictly OUTSIDE the `CGEventTap` callback (Gate 7).
  /// Never overwritten on resume by a post-edge read; frozen synchronously on `Fn` release.
  private(set) var inProcessClipboardBaseline: Int?
  private(set) var currentClosingCount: Int = 0

  var isTrackingFnPress: Bool { pressedAt != nil }
  var isEscCancellable: Bool { logicalPhase.isCancellableWithEsc }
  var hasPendingResume: Bool {
    if case .pendingBegin(_, let isResume) = logicalPhase { return isResume }
    return false
  }

  func isPressCancelled(_ id: UInt64) -> Bool {
    cancelledPressIDs.contains(id)
  }

  func clearEscRevocation() {
    turnRevokedByEsc = false
  }

  func syncFromEngine(
    phase: DictationPhase,
    handsFree: Bool,
    closingCount: Int,
    clipboardBaseline: Int?,
    preservePendingLookahead: Bool = false
  ) {
    currentClosingCount = closingCount
    if let clipboardBaseline {
      inProcessClipboardBaseline = clipboardBaseline
    } else if phase == .idle {
      inProcessClipboardBaseline = nil
    }
    if !preservePendingLookahead {
      logicalPhase = HotkeyLogicalPhase(enginePhase: phase)
      logicalHandsFree = handsFree
      if phase == .idle {
        cancelledPressIDs.removeAll()
      }
    }
  }

  func invalidateQueuedEffects() {
    abortEpoch &+= 1
  }

  func updateInProcessClipboardBaseline(_ changeCount: Int?) {
    inProcessClipboardBaseline = changeCount
  }

  func syncPhysicalFnState(_ down: Bool, pressedAt: TimeInterval?, stopOnRelease: Bool) {
    self.fnPhysicallyDown = down
    self.pressedAt = pressedAt
    self.stopOnRelease = stopOnRelease
  }

  func reduce(
    _ input: HotkeyInput,
    credentialProvider: () -> PressFocusCredential,
    now: ContinuousClock.Instant = .now
  ) -> HotkeyReduceResult {
    switch input {
    case .tapInterrupted:
      fnPhysicallyDown = false
      return invalidatePress(interrupted: true)

    case .systemDefined(let subtype, _):
      if subtype != 8 {
        return HotkeyReduceResult(shouldConsume: false, effects: [])
      }
      guard pressedAt != nil else {
        return HotkeyReduceResult(shouldConsume: false, effects: [])
      }
      return invalidatePress(interrupted: false)

    case .keyDown(let keyCode, _):
      if keyCode == HotkeyMonitor.escKeyCode && logicalPhase.isCancellableWithEsc {
        abortEpoch &+= 1
        let epoch = abortEpoch
        turnRevokedByEsc = true
        pressedAt = nil
        resumedClosingCount = nil
        stopOnRelease = false
        logicalHandsFree = false
        logicalPhase = .idle
        inProcessClipboardBaseline = nil
        cancelledPressIDs.removeAll()
        return HotkeyReduceResult(
          shouldConsume: true,
          effects: [.cancel(abortEpoch: epoch, playSound: true)]
        )
      }
      guard pressedAt != nil else {
        return HotkeyReduceResult(shouldConsume: false, effects: [])
      }
      return invalidatePress(interrupted: false)

    case .flagsChanged(let keyCode, let fnDown, let hasOtherModifiers, let timestamp):
      guard keyCode == HotkeyMonitor.fnKeyCode else {
        guard pressedAt != nil else {
          return HotkeyReduceResult(shouldConsume: false, effects: [])
        }
        return invalidatePress(interrupted: false)
      }

      guard fnDown != fnPhysicallyDown else {
        return HotkeyReduceResult(shouldConsume: false, effects: [])
      }
      fnPhysicallyDown = fnDown

      if fnDown && hasOtherModifiers {
        return HotkeyReduceResult(shouldConsume: false, effects: [])
      }

      if fnDown {
        // Exact branch parity: ignore Fn during `.delivering` or active press.
        guard logicalPhase != .delivering, pressedAt == nil else {
          return HotkeyReduceResult(shouldConsume: false, effects: [])
        }
        pressedAt = timestamp
        let isResume = (logicalPhase == .finalizing)
        resumedClosingCount = isResume ? currentClosingCount : nil
        // Exact branch parity: during hands-free listening, Fn-down ONLY marks stopOnRelease
        // and does NOT enter `.pendingBegin` or emit `.begin` (preserving Fn+Arrow in hands-free!).
        stopOnRelease = (logicalPhase == .listening && logicalHandsFree)
        guard !stopOnRelease else {
          return HotkeyReduceResult(shouldConsume: false, effects: [])
        }

        pressID &+= 1
        let pid = pressID
        activePressID = pid
        // Do NOT increment `abortEpoch` here so any queued mandatory `.finish` from the prior
        // press still executes in strict FIFO order before this `.begin(resume: true)`!
        let epoch = abortEpoch
        if !isResume {
          // Fresh session has no pre-established baseline until `begin` runs outside the tap (Gate 7).
          inProcessClipboardBaseline = nil
        }
        // Snapshot focus credential purely from in-memory monitor state (zero IPC in tap, Gate 1).
        let credential = credentialProvider()
        logicalPhase = .pendingBegin(pressID: pid, resume: isResume)
        logicalHandsFree = false
        return HotkeyReduceResult(
          shouldConsume: false,
          effects: [
            .begin(
              pressID: pid,
              abortEpoch: epoch,
              resume: isResume,
              pressCredential: credential,
              fnEdge: now
            )
          ]
        )
      } else if let start = pressedAt {
        pressedAt = nil
        resumedClosingCount = nil
        let wasStopOnRelease = stopOnRelease
        stopOnRelease = false

        let isListeningOrPending: Bool
        switch logicalPhase {
        case .listening, .pendingBegin:
          isListeningOrPending = true
        default:
          isListeningOrPending = false
        }
        guard isListeningOrPending else {
          return HotkeyReduceResult(shouldConsume: false, effects: [])
        }

        let epoch = abortEpoch
        let pid = activePressID
        if wasStopOnRelease || timestamp > start + 0.30 {
          let frozenBaseline = inProcessClipboardBaseline
          if let frozenBaseline {
            currentClosingCount = frozenBaseline
          }
          logicalPhase = .finalizing
          logicalHandsFree = false
          return HotkeyReduceResult(
            shouldConsume: false,
            effects: [
              .finish(
                pressID: pid,
                abortEpoch: epoch,
                frozenClipboardBaseline: frozenBaseline,
                baselineUnavailable: (frozenBaseline == nil),
                fnRelease: now
              )
            ]
          )
        } else {
          logicalHandsFree = true
          return HotkeyReduceResult(
            shouldConsume: false,
            effects: [.lockHandsFree(pressID: pid, abortEpoch: epoch)]
          )
        }
      }
      return HotkeyReduceResult(shouldConsume: false, effects: [])
    }
  }

  private func invalidatePress(interrupted: Bool) -> HotkeyReduceResult {
    guard pressedAt != nil else {
      return HotkeyReduceResult(shouldConsume: false, effects: [])
    }
    pressedAt = nil
    let restoreCount = resumedClosingCount
    let wasStopOnRelease = stopOnRelease
    resumedClosingCount = nil
    stopOnRelease = false
    let pid = activePressID

    if let restoreCount {
      // Cancel ONLY this resumed press (`pid`), keeping `abortEpoch` intact so any earlier press's
      // queued `.finish` seal still runs in FIFO order!
      cancelledPressIDs.insert(pid)
      let epoch = abortEpoch
      let frozen = inProcessClipboardBaseline ?? restoreCount
      logicalPhase = .finalizing
      logicalHandsFree = false
      return HotkeyReduceResult(
        shouldConsume: false,
        effects: [
          .invalidatePress(
            pressID: pid,
            abortEpoch: epoch,
            interrupted: interrupted,
            restoreClosingCount: restoreCount,
            frozenClipboardBaseline: frozen,
            baselineUnavailable: false
          )
        ]
      )
    } else if !wasStopOnRelease {
      if interrupted && (logicalPhase == .listening || isPendingBegin) {
        let epoch = abortEpoch
        let frozen = inProcessClipboardBaseline
        logicalPhase = .finalizing
        logicalHandsFree = false
        return HotkeyReduceResult(
          shouldConsume: false,
          effects: [
            .invalidatePress(
              pressID: pid,
              abortEpoch: epoch,
              interrupted: true,
              restoreClosingCount: nil,
              frozenClipboardBaseline: frozen,
              baselineUnavailable: (frozen == nil)
            )
          ]
        )
      } else {
        abortEpoch &+= 1
        let epoch = abortEpoch
        cancelledPressIDs.insert(pid)
        logicalPhase = .idle
        logicalHandsFree = false
        inProcessClipboardBaseline = nil
        return HotkeyReduceResult(
          shouldConsume: false,
          effects: [
            .invalidatePress(
              pressID: pid,
              abortEpoch: epoch,
              interrupted: false,
              restoreClosingCount: nil,
              frozenClipboardBaseline: nil,
              baselineUnavailable: true
            )
          ]
        )
      }
    }
    // Hands-free stopOnRelease invalidated (e.g. Fn+Arrow during hands-free): keep listening untouched!
    return HotkeyReduceResult(shouldConsume: false, effects: [])
  }

  private var isPendingBegin: Bool {
    if case .pendingBegin = logicalPhase { return true }
    return false
  }
}

private final class WeakMonitorBox: @unchecked Sendable {
  weak var monitor: HotkeyMonitor?

  init(monitor: HotkeyMonitor) {
    self.monitor = monitor
  }
}

private final class TapResource: @unchecked Sendable {
  let tap: CFMachPort
  let source: CFRunLoopSource
  let box: WeakMonitorBox
  private var released = false
  private var releaseUserInfo: (() -> Void)?

  init(
    tap: CFMachPort,
    source: CFRunLoopSource,
    box: WeakMonitorBox,
    releaseUserInfo: @escaping () -> Void
  ) {
    self.tap = tap
    self.source = source
    self.box = box
    self.releaseUserInfo = releaseUserInfo
  }

  func invalidate() {
    guard !released else { return }
    released = true
    box.monitor = nil
    CGEvent.tapEnable(tap: tap, enable: false)
    CFRunLoopRemoveSource(CFRunLoopGetMain(), source, .commonModes)
    CFMachPortInvalidate(tap)
    if let release = releaseUserInfo {
      releaseUserInfo = nil
      DispatchQueue.main.async { release() }
    }
  }

  deinit {
    invalidate()
  }
}

@MainActor
final class HotkeyMonitor {
  static let fnKeyCode: UInt16 = 63
  static let escKeyCode: UInt16 = 53

  private static let otherModifierMask: CGEventFlags = [
    .maskCommand, .maskControl, .maskShift, .maskAlternate,
  ]

  private var resource: TapResource?
  /// Fast-path predicates consulted directly in the C-level tap callback so 99.9% of regular
  /// typing bypasses `NSEvent` allocation and Swift dispatch entirely.
  var isTrackingFnPress: (() -> Bool)?
  var isEscCancellable: (() -> Bool)?
  /// Synchronous pure reducer handler returning `true` ONLY when `Esc` should be consumed.
  var onInput: ((HotkeyInput) -> Bool)?
  /// Legacy fallback handler (preserved if `onInput` is not wired).
  var onEvent: ((NSEvent) -> Bool)?
  var onInterruption: (() -> Void)?

  var isInstalled: Bool { resource != nil }

  func installIfTrusted() {
    guard resource == nil, AXIsProcessTrusted() else { return }
    let eventTypes: [UInt32] = [
      CGEventType.flagsChanged.rawValue,
      CGEventType.keyDown.rawValue,
      UInt32(NSEvent.EventType.systemDefined.rawValue),
    ]
    let mask = eventTypes.reduce(CGEventMask(0)) { $0 | (1 << $1) }
    let weakBox = WeakMonitorBox(monitor: self)
    let userInfo = Unmanaged.passRetained(weakBox).toOpaque()

    guard
      let tap = CGEvent.tapCreate(
        tap: .cgSessionEventTap,
        place: .headInsertEventTap,
        options: .defaultTap,
        eventsOfInterest: mask,
        callback: { _, type, event, pointer in
          guard let pointer else { return Unmanaged.passUnretained(event) }
          let box = Unmanaged<WeakMonitorBox>.fromOpaque(pointer).takeUnretainedValue()
          let shouldConsume = MainActor.assumeIsolated { () -> Bool in
            guard let monitor = box.monitor else { return false }
            return monitor.handleCGEvent(type: type, event: event)
          }
          return shouldConsume ? nil : Unmanaged.passUnretained(event)
        },
        userInfo: userInfo
      )
    else {
      Unmanaged<WeakMonitorBox>.fromOpaque(userInfo).release()
      return
    }

    guard let source = CFMachPortCreateRunLoopSource(nil, tap, 0) else {
      CFMachPortInvalidate(tap)
      Unmanaged<WeakMonitorBox>.fromOpaque(userInfo).release()
      return
    }

    let handle = TapResource(tap: tap, source: source, box: weakBox) {
      Unmanaged<WeakMonitorBox>.fromOpaque(userInfo).release()
    }
    resource = handle
    CFRunLoopAddSource(CFRunLoopGetMain(), source, .commonModes)
    CGEvent.tapEnable(tap: tap, enable: true)
  }

  private func handleCGEvent(type: CGEventType, event: CGEvent) -> Bool {
    if type == .tapDisabledByTimeout || type == .tapDisabledByUserInput {
      if let tap = resource?.tap { CGEvent.tapEnable(tap: tap, enable: true) }
      if let onInput {
        _ = onInput(.tapInterrupted)
      } else {
        onInterruption?()
      }
      return false
    }

    if let onInput {
      let timestamp = TimeInterval(event.timestamp) / 1_000_000_000.0
      switch type {
      case .keyDown:
        let keyCode = UInt16(event.getIntegerValueField(.keyboardEventKeycode))
        if keyCode == Self.escKeyCode && (isEscCancellable?() == true) {
          return onInput(.keyDown(keyCode: keyCode, timestamp: timestamp))
        }
        // Fast pass-through for 99.9% of regular typing: ZERO NSEvent allocation, ZERO dispatch.
        guard isTrackingFnPress?() == true else { return false }
        return onInput(.keyDown(keyCode: keyCode, timestamp: timestamp))

      case .flagsChanged:
        let keyCode = UInt16(event.getIntegerValueField(.keyboardEventKeycode))
        guard keyCode == Self.fnKeyCode || (isTrackingFnPress?() == true) else {
          return false
        }
        let flags = event.flags
        let fnDown = flags.contains(.maskSecondaryFn)
        let hasOther = !flags.intersection(Self.otherModifierMask).isEmpty
        return onInput(
          .flagsChanged(
            keyCode: keyCode,
            fnDown: fnDown,
            hasOtherModifiers: hasOther,
            timestamp: timestamp
          )
        )

      default:
        // System-defined media keys: only inspect subtype when actively tracking an Fn press.
        guard type.rawValue == UInt32(NSEvent.EventType.systemDefined.rawValue),
          isTrackingFnPress?() == true,
          let nsEvent = NSEvent(cgEvent: event)
        else { return false }
        return onInput(.systemDefined(subtype: nsEvent.subtype.rawValue, timestamp: timestamp))
      }
    }

    if let nsEvent = NSEvent(cgEvent: event), onEvent?(nsEvent) == true {
      return true
    }
    return false
  }

  func invalidate() {
    resource?.invalidate()
    resource = nil
  }
}
