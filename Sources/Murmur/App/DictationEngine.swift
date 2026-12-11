import AVFoundation
import AppKit
import Carbon

@MainActor
final class DictationEngine {
  // MARK: - Configuration & System Services
  let configStore: ConfigStore
  let defaults: UserDefaults
  let clipboard: ClipboardVault
  let hotkey = HotkeyMonitor()
  let hotkeyReducer = HotkeyReducer()
  let focusMonitor = FrontmostFocusMonitor()
  let prewarmer: SessionPrewarmer
  let metrics: LatencyMetrics

  /// Injectable effect dispatcher for `CGEventTap` hotkeys (production: async next-turn MainActor;
  /// tests can pause/flush to verify exact `Fn->Esc`, `Fn+Arrow`, and clipboard baseline races, Gate 7).
  var effectDispatcher: (@MainActor (@escaping @MainActor () -> Void) -> Void) = { work in
    DispatchQueue.main.async {
      MainActor.assumeIsolated {
        work()
      }
    }
  }

  /// Optional test hooks for deterministic delivery/permission/focus verification without live hardware/AX.
  var pasteExecutorOverride: ((FocusSnapshot, String) -> Bool)?
  var prepareTargetOverride: ((FocusSnapshot, String) -> PreparedPasteTarget?)?
  var postSnapshotFocusMatchOverride: ((FocusSnapshot) -> Bool)?
  var nativeProbeOverride: ((PreparedPasteTarget, TimeInterval) -> EarlyVerifyOutcome)?
  var finalVerifyOverride: ((FocusSnapshot, PreparedPasteTarget, String) -> Bool)?
  var micAuthorizedOverride: (() -> Bool)?
  var audioCaptureEnabled: Bool = true
  /// Bounded send/EOS timeout for retired Gemini segments before EOS is transmitted (Gate 3).
  var segmentSendTimeout: TimeInterval = 12.0
  /// Bounded EOS transmission timeout for the active finalizing turn (preserved across pre-send failover).
  var eosSendTimeout: TimeInterval = 12.0

  var onStateChange: (() -> Void)?
  var onNoticeAction: ((NoticeSignal) -> Void)?

  // MARK: - Live Session State (Coalesced Notification)
  private var batchDepth = 0
  private var batchDirty = false

  var phase: DictationPhase = .idle {
    didSet {
      if oldValue != phase {
        syncReducerPhase()
        updateMaintenanceTimerSchedule()
        notifyState()
      }
    }
  }
  var handsFree: Bool = false {
    didSet {
      if oldValue != handsFree {
        syncReducerPhase()
        notifyState()
      }
    }
  }
  var clipboardRoute: Bool = false {
    didSet {
      if oldValue != clipboardRoute { notifyState() }
    }
  }
  var level: Double = 0

  /// Accumulated verbatim transcript kept purely in memory (never displayed in the floating HUD
  /// and never persisted to disk).
  var transcript: String = ""
  /// Transient transcript held strictly while `.awaitingCopy` is on screen; cleared on copy/cancel/Fn.
  var pendingCopyText: String = ""
  var lastError: String? {
    didSet {
      if oldValue != lastError { notifyState() }
    }
  }

  // MARK: - System Readiness
  var micAuthorized: Bool = false
  var accessibilityTrusted: Bool = false
  var globeSetting: GlobeKeySetting = .doNothing

  var fnPhysicallyDown: Bool {
    get { hotkeyReducer.fnPhysicallyDown }
    set {
      hotkeyReducer.syncPhysicalFnState(
        newValue, pressedAt: hotkeyReducer.pressedAt, stopOnRelease: hotkeyReducer.stopOnRelease)
    }
  }
  var pressedAt: TimeInterval? {
    get { hotkeyReducer.pressedAt }
    set {
      hotkeyReducer.syncPhysicalFnState(
        hotkeyReducer.fnPhysicallyDown, pressedAt: newValue,
        stopOnRelease: hotkeyReducer.stopOnRelease)
    }
  }
  var stopOnRelease: Bool {
    get { hotkeyReducer.stopOnRelease }
    set {
      hotkeyReducer.syncPhysicalFnState(
        hotkeyReducer.fnPhysicallyDown, pressedAt: hotkeyReducer.pressedAt, stopOnRelease: newValue)
    }
  }

  // MARK: - Draining Segments (Gate 3: Bounded Old-Stream Tail Observation)
  private final class DrainingSegment {
    let index: Int
    let client: any LiveTranscriber
    let sealID: UInt64
    var text: String
    var settled: Bool = false
    var sendTimeoutWork: DispatchWorkItem?
    var settleWork: DispatchWorkItem?
    var deadlineWork: DispatchWorkItem?

    init(index: Int, client: any LiveTranscriber, initialText: String, sealID: UInt64) {
      self.index = index
      self.client = client
      self.sealID = sealID
      self.text = initialText
    }

    func cancelTimers() {
      sendTimeoutWork?.cancel()
      sendTimeoutWork = nil
      settleWork?.cancel()
      settleWork = nil
      deadlineWork?.cancel()
      deadlineWork = nil
    }
  }

  // MARK: - Runtime Internals
  var session: (any LiveTranscriber)?
  var capture: AudioCapture?
  var panel: CapsulePanel?
  var focus: FocusSnapshot? {
    didSet {
      focusWatch = focus?.watchChanges { [weak self] in
        guard let self, self.phase.isActiveSession else { return }
        self.invalidateFocusForCurrentSession()
      }
    }
  }

  private var focusWatch: FocusWatch?
  private(set) var focusInvalidated: Bool = false
  /// Decoupled from `activeDeliveryID` (Gate 2): `generation` tracks transport/capture lifecycle only;
  /// normal `teardown()` increments `generation` WITHOUT cancelling an active paste transaction.
  var generation = 0
  private var startCuePlayedGeneration = -1
  var onSoundCueForTesting: ((SoundCue) -> Void)?
  private var nextDictationID: UInt64 = 0
  private var activeDictationID: UInt64 = 0
  private var nextSessionID: UInt64 = 0
  private var nextSealID: UInt64 = 0
  /// Monotonic seal identifier owned by the active finalizing turn (`0` when idle/listening or
  /// for direct legacy tests that seal a client without `engine.finish()`). Preserved across
  /// transparent pre-send failover; distinguishes adjacent OpenAI commits on a reused socket (G3/G5).
  private var activeFinalizingSealID: UInt64 = 0
  private var activeTraceID: UInt64 = 0
  var activeConfigSnapshot: SessionConfigSnapshot?
  private var currentSessionText = ""
  private var currentClientReceivedTranscript = false
  private var retriedCurrentSession = false

  private struct PendingDeliveryWait {
    let generation: Int
    let sessionID: ObjectIdentifier?
    let observationRevision: UInt64
    let isHardDeadline: Bool
  }

  private var drainingSegments: [DrainingSegment] = []
  private var nextSegmentIndex = 0
  /// Monotonically bumped on every transcript update, settle-window restart, or segment transition
  /// so a retired draining segment can NEVER trigger delivery against a stale soft-settle wait (G3/G5).
  private var currentObservationRevision: UInt64 = 0
  private var pendingFinalConvergence: PendingDeliveryWait?
  /// Latches a one-shot 1.5s hard deadline that fired while a pre-post soft delivery held
  /// `activeDeliveryID`, so if that soft delivery aborts it immediately concludes once (Gate 5).
  private var deferredHardDeadline: (generation: Int, sessionID: ObjectIdentifier?)?

  // Gate 2: Single-owner delivery transaction & reentrant lifecycle cancellation state
  private var nextDeliveryID: UInt64 = 0
  private var revokedUpToDeliveryID: UInt64 = 0
  private var cancelEpoch: UInt64 = 0
  private var beginEpoch: UInt64 = 0
  private(set) var activeDeliveryID: UInt64?
  private var pendingPasteGeneration: Int?
  /// Records a provably uninterrupted `temp write -> self restore` changeCount within the same
  /// finalizing turn so soft-delivery superseding after `commitWrite` can retry auto-paste without
  /// overwriting the frozen Fn-release `closingCount` or trusting external writes (Gate 2).
  private var verifiedSelfRestoreBaseline:
    (generation: Int, baseClosingCount: Int, restoredChangeCount: Int)?
  private var deliveryTimerWork: DispatchWorkItem?
  private var deliveryDeadlineWork: DispatchWorkItem?
  private var deliveryDeadlineTimer: DispatchSourceTimer?

  private var pendingSealCount = 0
  /// Tracks deferred `controlQueue` operations (such as OpenAI `resumeCurrentSink()`) queued on
  /// the current `audioRouter` so a subsequent headless `finish()` queues its `.seal` strictly
  /// behind the deferred resume on the SAME shared router instead of dropping it while `ending`.
  private var pendingControlQueueOpsOnCurrentRouter = 0
  /// Maps active & draining captureIDs to their owning `dictationID` so tap/drain conversion
  /// errors arriving after `finish()` (`capture = nil`) or `resume` (`generation += 1`) are
  /// routed reliably to the active dictation and only discarded on explicit cancellation (Gate 3).
  private var captureDictationID: [UInt64: UInt64] = [:]

  // Gate 7: Frozen release clipboard baseline & pending tap effect lookahead tracking
  private var clipboardBaselineUnavailable = false
  private var hasFrozenTapBaseline = false
  private var pendingTapEffectCount = 0
  private var pendingResumeCount = 0

  private var isResumePending: Bool {
    hotkeyReducer.hasPendingResume || pendingResumeCount > 0
  }

  private func ownsDelivery(
    _ deliveryID: UInt64,
    expectedObservationRevision: UInt64? = nil
  ) -> Bool {
    guard activeDeliveryID == deliveryID,
      deliveryID > revokedUpToDeliveryID,
      phase != .listening,
      !hotkeyReducer.turnRevokedByEsc,
      !isResumePending
    else {
      return false
    }
    if let expectedObservationRevision,
      currentObservationRevision != expectedObservationRevision
    {
      return false
    }
    return true
  }

  private static func remainingSeconds(until instant: ContinuousClock.Instant) -> TimeInterval {
    let delta = ContinuousClock.now.duration(to: instant)
    return Double(delta.components.seconds) + Double(delta.components.attoseconds) / 1e18
  }

  private func cancelDeliveryDeadlineTimer() {
    deliveryDeadlineWork?.cancel()
    deliveryDeadlineWork = nil
    deliveryDeadlineTimer?.cancel()
    deliveryDeadlineTimer = nil
  }

  private func cancelEOSSendTimeout() {
    eosSendTimeoutWork?.cancel()
    eosSendTimeoutWork = nil
    eosSendTimeoutTimer?.cancel()
    eosSendTimeoutTimer = nil
  }

  private func hasPublishedSeal(_ sealID: UInt64, on client: any LiveTranscriber) -> Bool {
    guard client.endSent else { return false }
    return sealID == 0 || client.lastPublishedSealID == sealID
  }

  private func hasPublishedCurrentFinalizingEOS(on client: any LiveTranscriber) -> Bool {
    hasPublishedSeal(activeFinalizingSealID, on: client)
  }

  private func armEOSSendTimeout(
    generation token: Int,
    cancelEpoch myCancelEpoch: UInt64,
    beginEpoch myBeginEpoch: UInt64,
    sealID: UInt64,
    deadline: ContinuousClock.Instant
  ) {
    cancelEOSSendTimeout()
    let fire: @MainActor () -> Void = { [weak self] in
      guard let self, self.generation == token, self.phase == .finalizing,
        self.cancelEpoch == myCancelEpoch, self.beginEpoch == myBeginEpoch,
        self.activeFinalizingSealID == sealID,
        self.session?.hasWireSentEOS(forSealID: sealID) != true
      else { return }
      self.handleSessionFailure("连接超时", logCode: "eos_send_timeout")
    }
    let remaining = Self.remainingSeconds(until: deadline)
    if remaining <= 0.0 {
      let work = DispatchWorkItem {
        MainActor.assumeIsolated { fire() }
      }
      eosSendTimeoutWork = work
      DispatchQueue.main.async(execute: work)
      return
    }
    let timer = DispatchSource.makeTimerSource(flags: .strict, queue: .main)
    timer.schedule(deadline: .now() + remaining, leeway: .milliseconds(5))
    timer.setEventHandler {
      MainActor.assumeIsolated { fire() }
    }
    eosSendTimeoutTimer = timer
    timer.resume()
  }

  private func effectiveExpectedClipboardCount() -> Int {
    if let verified = verifiedSelfRestoreBaseline,
      verified.generation == generation,
      verified.baseClosingCount == closingCount
    {
      return verified.restoredChangeCount
    }
    return closingCount
  }

  private func consumeDeferredHardDeadlineIfApplicable() {
    guard let pending = deferredHardDeadline else { return }
    deferredHardDeadline = nil
    guard activeDeliveryID == nil,
      phase == .finalizing,
      generation == pending.generation,
      session.map(ObjectIdentifier.init) == pending.sessionID,
      !hotkeyReducer.turnRevokedByEsc,
      !isResumePending
    else { return }
    concludeObservation()
  }

  /// Releases a pre-post delivery transaction cleanly if this `deliveryID` still owns the slot
  /// (preventing `activeDeliveryID` leaks on Fn resume / consumed Esc while ensuring strictly-once
  /// clipboard restore and never touching a newer superseding deliveryID, Gate 2/G7).
  private func abortPrePostDeliveryIfStillMine(
    _ deliveryID: UInt64,
    unclaimedPasteGeneration: Int? = nil,
    claimedPasteGeneration: Int? = nil,
    selfRestoreOriginGeneration: Int? = nil,
    selfRestoreBaseClosingCount: Int? = nil
  ) {
    var restoredChangeCount: Int?
    if let pasteGen = unclaimedPasteGeneration {
      restoredChangeCount = clipboard.restore(ifOwnedBy: pasteGen)
    } else if let pasteGen = claimedPasteGeneration, pendingPasteGeneration == pasteGen {
      pendingPasteGeneration = nil
      restoredChangeCount = clipboard.restore(ifOwnedBy: pasteGen)
    }
    if let restoredCount = restoredChangeCount,
      let originGen = selfRestoreOriginGeneration,
      let baseClosing = selfRestoreBaseClosingCount,
      generation == originGen,
      closingCount == baseClosing,
      phase == .finalizing,
      !hotkeyReducer.turnRevokedByEsc
    {
      verifiedSelfRestoreBaseline = (
        generation: originGen,
        baseClosingCount: baseClosing,
        restoredChangeCount: restoredCount
      )
    } else if unclaimedPasteGeneration != nil || claimedPasteGeneration != nil {
      verifiedSelfRestoreBaseline = nil
    }
    if activeDeliveryID == deliveryID {
      activeDeliveryID = nil
    }
    consumeDeferredHardDeadlineIfApplicable()
  }

  private func shouldRunClient(_ client: any LiveTranscriber) -> Bool {
    guard !client.closed else { return false }
    return session === client || drainingSegments.contains(where: { $0.client === client })
  }

  var prefix = ""
  var closingCount = 0 {
    didSet {
      hotkeyReducer.syncFromEngine(
        phase: phase,
        handsFree: handsFree,
        closingCount: closingCount,
        clipboardBaseline: hasFrozenTapBaseline ? closingCount : nil,
        preservePendingLookahead: pendingTapEffectCount > 0
      )
    }
  }
  var expires = Date()
  var sessionStartedAt = Date.distantPast
  var lastVoice = Date.distantPast
  var lastConfirmation = Date.distantPast
  private var lastSystemStateRefresh = Date.distantPast
  private var maintenanceTimer: Timer?
  private var maintenanceInterval: TimeInterval?
  private var settleWorkItem: DispatchWorkItem?
  private var observationDeadlineWorkItem: DispatchWorkItem?
  private var eosSendTimeoutWork: DispatchWorkItem?
  private var eosSendTimeoutTimer: DispatchSourceTimer?

  /// Long hands-free Gemini Live sessions rotate to a fresh zero-history WebSocket at natural
  /// silence boundaries so server-side session context never grows unbounded.
  static let geminiHandsFreeRotationInterval: TimeInterval = 55.0
  static let geminiHandsFreeWarmAheadInterval: TimeInterval = 48.0
  static let geminiRotationSilenceWindow: TimeInterval = 1.6
  static let blindPasteRestoreDelay: TimeInterval = 0.20
  static let nativePasteMaxRestoreDelay: TimeInterval = 0.16
  /// Explicit MainActor deadline budget beyond the compatibility paste window (80 ms AX verify +
  /// 20 ms dispatch margin) so a backlogged serial `axWorkerQueue` can never hold clipboard past cap.
  static let finalVerifyBudget: TimeInterval = 0.10

  private var observers: [NSObjectProtocol] = []
  private var installed = false
  private var lastSyncedLaunchAtLogin: Bool?
  private(set) var audioRouter = AudioStreamRouter()
  private var lastHUDLevelUpdate: ContinuousClock.Instant = .now

  // MARK: - Read-Only Config Accessors
  var provider: TranscriberProvider { configStore.activeProvider }
  var activeModel: String { configStore.activeModel }
  var soundEnabled: Bool { configStore.soundEnabled }
  var hasActiveAPIKey: Bool { configStore.hasActiveAPIKey }
  var configError: String? { configStore.lastError }

  var statusSummary: String {
    if let err = configStore.lastError {
      return "⚠ 配置解析失败：\(err)"
    }
    if !configStore.hasActiveAPIKey {
      return "⚠ 未配置 \(provider.displayName) API Key"
    }
    if !accessibilityTrusted {
      return "⚠ 需授予辅助功能权限"
    }
    if !micAuthorized {
      return "⚠ 需授予麦克风权限"
    }
    if let err = lastError {
      return "⚠ \(err)"
    }
    return "\(provider.displayName) · \(activeModel)"
  }

  var menuBarSymbol: String {
    switch phase {
    case .listening:
      return handsFree ? "waveform.circle.fill" : "waveform.badge.mic"
    case .awaitingCopy:
      return "doc.on.clipboard"
    case .finalizing, .delivering, .empty:
      return "waveform"
    case .notice:
      return "waveform.badge.exclamationmark"
    default:
      if configStore.lastError != nil || !configStore.hasActiveAPIKey || lastError != nil {
        return "waveform.badge.exclamationmark"
      }
      return "waveform"
    }
  }

  var hasCustomHUDPosition: Bool {
    abs(defaults.double(forKey: "hudX")) > 0.5 || abs(defaults.double(forKey: "hudY")) > 0.5
  }

  init(
    configStore: ConfigStore = ConfigStore(createTemplateIfMissing: true),
    defaults: UserDefaults = .standard,
    clipboard: ClipboardVault = ClipboardVault(),
    prewarmer: SessionPrewarmer? = nil,
    metrics: LatencyMetrics = .shared
  ) {
    self.configStore = configStore
    self.defaults = defaults
    self.clipboard = clipboard
    let isTestEnv =
      ProcessInfo.processInfo.environment["XCTestConfigurationFilePath"] != nil
      || ProcessInfo.processInfo.environment["SWIFT_TESTING"] != nil
    self.prewarmer = prewarmer ?? SessionPrewarmer(startNetworkMonitor: !isTestEnv)
    self.metrics = metrics

    // Ensure no legacy silent transcript cache remains persisted in UserDefaults.
    defaults.removeObject(forKey: "lastTranscript")

    configStore.onConnectionConfigChanged = { [weak self] in
      self?.prewarmer.invalidateAll()
    }
    configStore.onReload = { [weak self] in
      guard let self else { return }
      if self.configStore.lastError == nil {
        self.lastError = nil
        self.syncLaunchAtLoginIfNeeded()
      } else {
        self.prewarmer.invalidateAll()
      }
      self.notifyState()
    }

    focusMonitor.onFocusEvent = { [weak self] _, _ in
      guard let self, self.phase.isActiveSession || self.activeDeliveryID != nil else { return }
      self.invalidateFocusForCurrentSession()
    }

    refreshSystemState()
  }

  func batchStateUpdate(_ mutations: () -> Void) {
    batchDepth += 1
    mutations()
    batchDepth -= 1
    if batchDepth == 0 && batchDirty {
      batchDirty = false
      panel?.sync(with: self)
      onStateChange?()
    }
  }

  private func notifyState() {
    if batchDepth > 0 {
      batchDirty = true
      return
    }
    panel?.sync(with: self)
    onStateChange?()
  }

  private func syncReducerPhase(force: Bool = false) {
    hotkeyReducer.syncFromEngine(
      phase: phase,
      handsFree: handsFree,
      closingCount: closingCount,
      clipboardBaseline: nil,
      preservePendingLookahead: !force && pendingTapEffectCount > 0
    )
  }

  private func syncLaunchAtLoginIfNeeded() {
    guard installed else { return }
    let desired = configStore.launchAtLogin
    guard lastSyncedLaunchAtLogin != desired else { return }
    lastSyncedLaunchAtLogin = desired
    LaunchAtLogin.setEnabled(desired)
  }

  // MARK: - Lifecycle Installation
  func install() {
    guard !installed else { return }
    installed = true

    configStore.startWatching()
    syncLaunchAtLoginIfNeeded()
    focusMonitor.attachToFrontmostIfAvailable()

    // Wire zero-allocation, zero-IPC C-level tap path through HotkeyReducer (Gate 7).
    hotkey.isTrackingFnPress = { [weak self] in
      self?.hotkeyReducer.isTrackingFnPress ?? false
    }
    hotkey.isEscCancellable = { [weak self] in
      self?.hotkeyReducer.isEscCancellable ?? false
    }
    hotkey.onInput = { [weak self] input in
      guard let self else { return false }
      return self.processTapInput(input)
    }
    hotkey.onInterruption = { [weak self] in
      guard let self else { return }
      _ = self.processTapInput(.tapInterrupted)
    }
    hotkey.installIfTrusted()

    observers.append(
      NSWorkspace.shared.notificationCenter.addObserver(
        forName: NSWorkspace.didActivateApplicationNotification,
        object: nil,
        queue: .main
      ) { [weak self] note in
        guard
          let activated = note.userInfo?[NSWorkspace.applicationUserInfoKey]
            as? NSRunningApplication
        else { return }
        MainActor.assumeIsolated {
          self?.applicationActivated(activated.processIdentifier)
        }
      }
    )

    observers.append(
      NSWorkspace.shared.notificationCenter.addObserver(
        forName: NSWorkspace.didWakeNotification,
        object: nil,
        queue: .main
      ) { [weak self] _ in
        MainActor.assumeIsolated {
          self?.prewarmer.invalidateAll()
          self?.focusMonitor.attachToFrontmostIfAvailable()
          self?.refreshSystemState()
        }
      }
    )

    observers.append(
      NotificationCenter.default.addObserver(
        forName: .AVAudioEngineConfigurationChange,
        object: nil,
        queue: .main
      ) { [weak self] note in
        let engine = note.object as? AVAudioEngine
        MainActor.assumeIsolated {
          if let engine { self?.audioConfigurationChanged(engine) }
        }
      }
    )

    observers.append(
      NotificationCenter.default.addObserver(
        forName: NSApplication.didBecomeActiveNotification,
        object: nil,
        queue: .main
      ) { [weak self] _ in
        MainActor.assumeIsolated {
          self?.refreshSystemState()
        }
      }
    )

    updateMaintenanceTimerSchedule()
  }

  /// Idle-zero maintenance timer (Workstream 7):
  /// - Active session (`.listening` / `.finalizing`): 0.25 s timer for hands-free fuse, 48–55 s
  ///   Gemini rotation, and fallback focus check (skipped when `FocusWatch.isFullySubscribed`).
  /// - Healthy `.idle`: timer completely invalidated (0 wakeups/sec).
  /// - Missing permissions in `.idle`: low-frequency 2.0 s timer (`tolerance = 0.5`).
  private func updateMaintenanceTimerSchedule() {
    guard installed else {
      maintenanceTimer?.invalidate()
      maintenanceTimer = nil
      maintenanceInterval = nil
      return
    }

    let desiredInterval: TimeInterval?
    if phase.isActiveSession {
      desiredInterval = 0.25
    } else {
      let needsPermissionPoll =
        !hotkey.isInstalled || !accessibilityTrusted || !micAuthorized || !globeSetting.isClean
      desiredInterval = needsPermissionPoll ? 2.0 : nil
    }

    guard desiredInterval != maintenanceInterval else { return }
    maintenanceTimer?.invalidate()
    maintenanceTimer = nil
    maintenanceInterval = desiredInterval

    guard let interval = desiredInterval else { return }
    let timer = Timer(timeInterval: interval, repeats: true) { [weak self] _ in
      MainActor.assumeIsolated {
        guard let self else { return }
        if self.phase.isActiveSession {
          if self.focusWatch?.isFullySubscribed != true {
            self.checkFocus()
          } else if IsSecureEventInputEnabled() {
            self.invalidateFocusForCurrentSession()
          }
          self.finishIfExpired()
          self.warmGeminiRotationIfNeeded()
          self.rotateGeminiSessionIfNeeded()
        } else {
          let needsPoll =
            !self.hotkey.isInstalled || !self.accessibilityTrusted || !self.micAuthorized
            || !self.globeSetting.isClean
          if needsPoll && Date().timeIntervalSince(self.lastSystemStateRefresh) >= 2.0 {
            self.refreshSystemState()
          } else if !needsPoll {
            self.updateMaintenanceTimerSchedule()
          }
        }
      }
    }
    if interval >= 1.0 {
      timer.tolerance = 0.5
    }
    maintenanceTimer = timer
    RunLoop.main.add(timer, forMode: .common)
  }

  func refreshSystemState() {
    lastSystemStateRefresh = Date()
    var changed = false
    let mic = AVCaptureDevice.authorizationStatus(for: .audio) == .authorized
    if mic != micAuthorized {
      micAuthorized = mic
      changed = true
    }
    let ax = AXIsProcessTrusted()
    if ax != accessibilityTrusted {
      accessibilityTrusted = ax
      changed = true
    }
    if installed && ax {
      if !hotkey.isInstalled { hotkey.installIfTrusted() }
      if !focusMonitor.bothNotificationsSubscribed {
        focusMonitor.attachToFrontmostIfAvailable()
      }
    }
    let globe = GlobeKeySetting.current()
    if globe != globeSetting {
      globeSetting = globe
      changed = true
    }
    updateMaintenanceTimerSchedule()
    if changed { notifyState() }
  }

  func finishIfExpired(now: Date = Date()) {
    if phase == .listening && handsFree && now >= expires { finish() }
  }

  func warmGeminiRotationIfNeeded(now: Date = Date()) {
    guard phase == .listening, handsFree, activeDictationID > 0,
      let current = session, current.provider == .gemini, !current.ending, !current.closed,
      let activeSnap = activeConfigSnapshot, activeSnap.provider == .gemini,
      configStore.lastError == nil, configStore.prewarmEnabled
    else { return }
    guard now.timeIntervalSince(sessionStartedAt) >= Self.geminiHandsFreeWarmAheadInterval else {
      return
    }
    let liveSnap = configStore.sessionSnapshot(for: .gemini)
    guard liveSnap.prewarmEnabled, liveSnap.prewarmKey == activeSnap.prewarmKey else { return }
    _ = prewarmer.warmRotationCandidate(
      dictationID: activeDictationID,
      segmentIndex: nextSegmentIndex,
      snapshot: liveSnap,
      now: now
    )
  }

  /// Rotates a long-running hands-free Gemini Live WebSocket during a natural silence gap so
  /// server-side context stays bounded while preserving confirmed text locally in `prefix`
  /// and completing any admitted audio/tail observation on the retired stream (Gate 3).
  @discardableResult
  func rotateGeminiSessionIfNeeded(
    now: Date = Date(),
    makeClient: (() -> any LiveTranscriber)? = nil
  ) -> Bool {
    guard phase == .listening, handsFree,
      let current = session, current.provider == .gemini, !current.ending, !current.closed
    else { return false }
    guard now.timeIntervalSince(sessionStartedAt) >= Self.geminiHandsFreeRotationInterval else {
      return false
    }
    let hasConfirmedTail = !transcript.isEmpty && lastConfirmation >= lastVoice
    let silentEnough =
      lastVoice == .distantPast
      || now.timeIntervalSince(lastVoice) >= Self.geminiRotationSilenceWindow
    guard hasConfirmedTail || silentEnough else { return false }

    let snapshot = activeConfigSnapshot ?? configStore.sessionSnapshot(for: .gemini)
    guard makeClient != nil || !snapshot.apiKey.isEmpty else { return false }

    // 1. Obtain replacement zero-history client (leasing matching `.ready` or `.warming` rotation
    //    candidate so two connections never coexist; evicting any stale candidate, Gate 6).
    let leasedRotation: (client: any LiveTranscriber, wasReady: Bool)? = {
      guard makeClient == nil, configStore.lastError == nil, configStore.prewarmEnabled else {
        prewarmer.invalidateRotationCandidate()
        return nil
      }
      let liveSnap = configStore.sessionSnapshot(for: .gemini)
      guard liveSnap.prewarmKey == snapshot.prewarmKey else {
        prewarmer.invalidateRotationCandidate()
        return nil
      }
      return prewarmer.acquireRotationCandidate(for: liveSnap, now: now)
    }()
    let fresh =
      makeClient?()
      ?? leasedRotation?.client
      ?? TranscriberFactory.make(
        provider: .gemini,
        model: snapshot.model,
        endpoint: snapshot.endpoint
      )

    // Transfer active telemetry ownership cleanly from retired segment to `fresh` so intermediate
    // rotation EOS can never overwrite the final post-release `releaseToEosSentMs` (Workstream 7).
    current.attachMetrics(nil, traceID: 0)
    fresh.attachMetrics(metrics, traceID: activeTraceID)
    pendingFinalConvergence = nil

    // 2. Atomically switch the live audio router to the new client AND seal the previous client
    //    with a dedicated monotonic `rotationSealID` if it admitted audio or has pending commands —
    //    eliminating any race between an in-flight tap callback and `oldClient.finish()` (Gate 3).
    nextSessionID &+= 1
    let freshSessionID = nextSessionID
    nextSealID &+= 1
    let rotationSealID = nextSealID
    audioRouter.switchSinkAndSealPreviousIfTouched(
      to: fresh.ingressSink, sessionID: freshSessionID, previousSealID: rotationSealID)

    // 3. Retire old client: untouched empty clients close synchronously (`StreamingTests:251-295`);
    //    clients that admitted audio or have pending commands complete their seal + bounded tail
    //    observation in `drainingSegments` and merge in exact source-segment order!
    if currentSessionText.isEmpty && drainingSegments.isEmpty && transcript != prefix {
      prefix = transcript
    }
    retireClientForNewSegment(
      current,
      currentText: currentSessionText,
      pendingExternalSeal: false,
      sealID: rotationSealID
    )
    currentSessionText = ""
    currentClientReceivedTranscript = false
    retriedCurrentSession = false

    attach(fresh)
    currentObservationRevision &+= 1
    sessionStartedAt = now
    if makeClient == nil && leasedRotation == nil {
      let apiKey = snapshot.apiKey
      Task { @MainActor [weak self, weak fresh] in
        guard let self, let fresh, self.shouldRunClient(fresh) else { return }
        await fresh.run(key: apiKey)
      }
    }
    return true
  }

  func audioConfigurationChanged(_ engine: AVAudioEngine) {
    guard let capture, capture.engine === engine, phase == .listening else { return }
    let capturedID = capture.captureID
    if capture.shouldVerifyRouteOnControlQueue {
      // Serialize route check on `AudioCapture.controlQueue` after any in-flight `startAsync`
      // device switch completes so healthy startups are never misclassified as disconnects (Gate 3).
      capture.verifyRouteIntactAsync { [weak self] cid, intact in
        guard !intact else { return }
        DispatchQueue.main.async {
          MainActor.assumeIsolated {
            guard let self, self.capture?.captureID == cid, self.phase == .listening else { return }
            self.handleSessionFailure("麦克风连接已改变", logCode: "audio_route_changed")
          }
        }
      }
      return
    }
    guard !capture.routeIsIntact(devices: AudioDeviceManager.inputDevices()),
      self.capture?.captureID == capturedID
    else { return }
    handleSessionFailure("麦克风连接已改变", logCode: "audio_route_changed")
  }

  // MARK: - Hotkey Handling (Strictly Fn + Esc via Synchronous HotkeyReducer, Gate 7)

  /// Production `CGEventTap` entry point: synchronously reduces gesture state & Esc consumption
  /// in microseconds (zero IPC!) and dispatches heavy side effects via `effectDispatcher`.
  @discardableResult
  func processTapInput(_ input: HotkeyInput, now: ContinuousClock.Instant = .now) -> Bool {
    let result = hotkeyReducer.reduce(
      input,
      credentialProvider: { [weak self] in
        self?.focusMonitor.currentCredential() ?? .unavailable
      },
      now: now
    )
    let hasResumeEffect = result.effects.contains { effect in
      if case .begin(_, _, let resume, _, _) = effect { return resume }
      return false
    }
    if result.shouldConsume {
      // Pure in-memory immediate cancellation of pending delivery/observation timers (zero IPC!)
      // so a consumed Esc can NEVER allow a queued timer to commit clipboard or post Cmd+V (Gate 7/G2).
      if let currentID = activeDeliveryID {
        revokedUpToDeliveryID = max(revokedUpToDeliveryID, currentID)
      }
      pendingFinalConvergence = nil
      deferredHardDeadline = nil
      pendingResumeCount = 0
      settleWorkItem?.cancel()
      settleWorkItem = nil
      observationDeadlineWorkItem?.cancel()
      observationDeadlineWorkItem = nil
      cancelEOSSendTimeout()
      deliveryTimerWork?.cancel()
      deliveryTimerWork = nil
      cancelDeliveryDeadlineTimer()
    } else if hasResumeEffect {
      // Pure in-memory permanent revocation of any in-flight pre-post delivery on the Fn resume edge
      // so even if the resume effect runs BEFORE a reentrant board read returns, the old delivery
      // can NEVER regain ownership, paste, or tear down the resumed listening session (Gate 2/G7).
      if let currentID = activeDeliveryID, phase != .delivering {
        revokedUpToDeliveryID = max(revokedUpToDeliveryID, currentID)
      }
      pendingResumeCount += 1
      pendingFinalConvergence = nil
      deferredHardDeadline = nil
      settleWorkItem?.cancel()
      settleWorkItem = nil
      observationDeadlineWorkItem?.cancel()
      observationDeadlineWorkItem = nil
    }
    if !result.effects.isEmpty {
      let effects = result.effects
      pendingTapEffectCount += 1
      effectDispatcher { [weak self] in
        guard let self else { return }
        self.pendingTapEffectCount = max(0, self.pendingTapEffectCount - 1)
        for effect in effects {
          if case .begin(_, _, let resume, _, _) = effect, resume {
            self.pendingResumeCount = max(0, self.pendingResumeCount - 1)
          }
          self.executeHotkeyEffect(effect, fromTap: true)
        }
      }
    }
    return result.shouldConsume
  }

  func hotkeyInterrupted() {
    let result = hotkeyReducer.reduce(
      .tapInterrupted,
      credentialProvider: { [weak self] in
        self?.focusMonitor.currentCredential() ?? .unavailable
      }
    )
    for effect in result.effects {
      executeHotkeyEffect(effect, fromTap: false)
    }
  }

  /// Synchronous `NSEvent` compatibility entry point (used by `HotkeyTests`); executes the exact
  /// same `HotkeyReducer` synchronously inline so existing synchronous assertions remain valid.
  func handleKeyEvent(_ event: NSEvent) {
    let input: HotkeyInput
    switch event.type {
    case .systemDefined:
      input = .systemDefined(subtype: event.subtype.rawValue, timestamp: event.timestamp)
    case .keyDown:
      input = .keyDown(keyCode: event.keyCode, timestamp: event.timestamp)
    case .flagsChanged:
      let fnDown = event.modifierFlags.contains(.function)
      let hasOther = !event.modifierFlags.intersection([.command, .control, .shift, .option]).isEmpty
      input = .flagsChanged(
        keyCode: event.keyCode,
        fnDown: fnDown,
        hasOtherModifiers: hasOther,
        timestamp: event.timestamp
      )
    default:
      input = .keyDown(keyCode: event.keyCode, timestamp: event.timestamp)
    }

    let result = hotkeyReducer.reduce(
      input,
      credentialProvider: { [weak self] in
        self?.focusMonitor.currentCredential() ?? .unavailable
      }
    )
    for effect in result.effects {
      executeHotkeyEffect(effect, fromTap: false)
    }
  }

  private func executeHotkeyEffect(_ effect: HotkeyEffect, fromTap: Bool) {
    // Discard effects superseded by an explicit `Esc` cancel / fresh invalidation / admission rollback,
    // while ALWAYS preserving an earlier press's mandatory `.finish` ahead of a new `.begin(resume: true)`!
    guard effect.abortEpoch == hotkeyReducer.abortEpoch else { return }

    switch effect {
    case .begin(let pid, let abortEpoch, let resume, let credential, let fnEdge):
      guard !hotkeyReducer.isPressCancelled(pid) else { return }
      begin(
        resume: resume,
        pressCredential: fromTap ? credential : nil,
        fnEdge: fnEdge,
        tapPressID: pid,
        tapAbortEpoch: abortEpoch
      )

    case .lockHandsFree(let pid, _):
      guard !hotkeyReducer.isPressCancelled(pid), phase == .listening else { return }
      handsFree = true
      playStartCueIfNeeded(forGeneration: generation)
      showCapsule()

    case .finish(let pid, _, let frozenBaseline, let baselineUnavailable, let fnRelease):
      guard !hotkeyReducer.isPressCancelled(pid) else { return }
      finish(
        frozenClipboardBaseline: fromTap ? frozenBaseline : nil,
        baselineUnavailable: fromTap ? baselineUnavailable : false,
        fnRelease: fnRelease
      )

    case .cancel(_, let playSound):
      if playSound {
        self.playSound(.cancel)
      }
      cancel()

    case .invalidatePress(
      _, _, let interrupted, let restoreClosingCount, let frozenBaseline, let baselineUnavailable
    ):
      if let count = restoreClosingCount {
        if phase == .listening {
          finish(
            frozenClipboardBaseline: fromTap ? (frozenBaseline ?? count) : nil,
            baselineUnavailable: fromTap ? baselineUnavailable : false
          )
          closingCount = count
        } else if phase == .finalizing {
          // A resume press was cancelled by a combo (e.g., Fn+Arrow) before `.begin(resume: true)`
          // ran: restore observation timers for the still-finalizing turn!
          rearmObservationAfterCancelledResume()
        }
      } else if interrupted && phase == .listening {
        finish(
          frozenClipboardBaseline: fromTap ? frozenBaseline : nil,
          baselineUnavailable: fromTap ? baselineUnavailable : false
        )
      } else {
        cancel()
      }
    }
  }

  private func rearmObservationAfterCancelledResume() {
    guard phase == .finalizing, !hotkeyReducer.turnRevokedByEsc, !isResumePending else { return }
    guard let client = session else {
      if !transcript.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
        deliver()
      }
      return
    }
    guard hasPublishedCurrentFinalizingEOS(on: client) else { return }
    let token = generation
    if !client.hasPendingCommittedItems
      && !transcript.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    {
      scheduleSettleDelivery(for: client, delay: 0.22)
    }
    observationDeadlineWorkItem?.cancel()
    let deadline = DispatchWorkItem { [weak self, weak client] in
      MainActor.assumeIsolated {
        guard let self, let client, self.session === client, self.generation == token,
          self.phase == .finalizing, !self.hotkeyReducer.turnRevokedByEsc, !self.isResumePending
        else { return }
        self.concludeObservation()
      }
    }
    observationDeadlineWorkItem = deadline
    DispatchQueue.main.asyncAfter(deadline: .now() + 1.5, execute: deadline)
  }

  // MARK: - Session Lifecycle (Parallel Cold Connect + Lossless Seal + Draining Segments)
  func prepareTranscript(resume: Bool) -> (any LiveTranscriber)? {
    let previousSealID = activeFinalizingSealID
    pendingFinalConvergence = nil
    deferredHardDeadline = nil
    verifiedSelfRestoreBaseline = nil
    activeFinalizingSealID = 0
    cancelEOSSendTimeout()
    currentObservationRevision &+= 1
    if resume, phase == .finalizing, let live = session, live.provider != .gemini {
      generation += 1
      settleWorkItem?.cancel()
      settleWorkItem = nil
      observationDeadlineWorkItem?.cancel()
      observationDeadlineWorkItem = nil
      if audioRouter.currentSink() !== live.ingressSink {
        nextSessionID &+= 1
        audioRouter.switchSink(to: live.ingressSink, sessionID: nextSessionID)
      }
      if pendingSealCount > 0 || pendingControlQueueOpsOnCurrentRouter > 0 {
        // Route deferred cycle increment through the shared `audioRouter` so if a pre-send
        // failover migrates `audioRouter` from `oldSink -> replacementSink` before `controlQueue`
        // runs this block, `resumeCurrentSink()` opens the next cycle on the replacement sink (G3/G6)!
        let sharedRouter = audioRouter
        pendingControlQueueOpsOnCurrentRouter += 1
        AudioCapture.controlQueue.async { [weak self] in
          sharedRouter.resumeCurrentSink()
          DispatchQueue.main.async {
            MainActor.assumeIsolated {
              guard let self, self.audioRouter === sharedRouter else { return }
              self.pendingControlQueueOpsOnCurrentRouter = max(
                0, self.pendingControlQueueOpsOnCurrentRouter - 1)
            }
          }
        }
      } else {
        live.resumeAudio()
      }
      return live
    }

    if resume, phase == .finalizing, let oldGemini = session, oldGemini.provider == .gemini {
      // Preserve admitted audio & bounded tail observation on non-empty old Gemini stream (Gate 3);
      // untouched empty clients close synchronously (`StreamingTests:251-295`).
      generation += 1
      settleWorkItem?.cancel()
      settleWorkItem = nil
      observationDeadlineWorkItem?.cancel()
      observationDeadlineWorkItem = nil
      session = nil
      if currentSessionText.isEmpty && drainingSegments.isEmpty && transcript != prefix {
        prefix = transcript
      }
      let retiredSealID: UInt64
      if previousSealID > 0 {
        retiredSealID = previousSealID
      } else if !oldGemini.ending && pendingSealCount == 0 {
        nextSealID &+= 1
        retiredSealID = nextSealID
      } else {
        retiredSealID = 0
      }
      retireClientForNewSegment(
        oldGemini,
        currentText: currentSessionText,
        pendingExternalSeal: pendingSealCount > 0,
        sealID: retiredSealID
      )
      currentSessionText = ""
      currentClientReceivedTranscript = false
      retriedCurrentSession = false
      pendingCopyText = ""
      transcript = composedTranscript()
      lastVoice = .distantPast
      lastConfirmation = .distantPast
      expires = Date().addingTimeInterval(300)
      return nil
    }

    teardown(discardAudio: true)
    discardAllDrainingSegments()
    pendingCopyText = ""
    prefix = resume ? transcript : ""
    currentSessionText = ""
    transcript = prefix
    currentClientReceivedTranscript = false
    retriedCurrentSession = false
    lastVoice = .distantPast
    lastConfirmation = .distantPast
    expires = Date().addingTimeInterval(300)
    return nil
  }

  func begin(
    resume: Bool = false,
    pressCredential: PressFocusCredential? = nil,
    fnEdge: ContinuousClock.Instant = .now,
    tapPressID: UInt64? = nil,
    tapAbortEpoch: UInt64? = nil
  ) {
    guard phase != .delivering else { return }
    beginEpoch &+= 1
    let myBeginEpoch = beginEpoch
    let myCancelEpoch = cancelEpoch
    let expectedAbortEpoch = tapAbortEpoch ?? hotkeyReducer.abortEpoch

    func beginStillValid() -> Bool {
      guard beginEpoch == myBeginEpoch,
        cancelEpoch == myCancelEpoch,
        phase != .delivering,
        hotkeyReducer.abortEpoch == expectedAbortEpoch
      else {
        return false
      }
      if let tapPressID, hotkeyReducer.isPressCancelled(tapPressID) {
        return false
      }
      return true
    }

    if activeDeliveryID != nil {
      // Permanently revoke & clean up any pre-post delivery whose IPC has not yet unwound (Gate 2/G7).
      abortActiveDeliveryAndRestoreClipboard()
      // Re-verify lifecycle after clipboard restore IPC so a reentrant Esc/cancel/shutdown
      // inside `restore()` NEVER allows this `begin()` to re-enter `.listening` (Gate 2/G7)!
      guard beginStillValid() else { return }
    }

    // Lock existing dictation snapshot BEFORE `prepareTranscript(resume: true)` so mid-dictation
    // config edits or temporary parse errors never switch providers or break an active resume!
    let lockedResumeSnapshot: SessionConfigSnapshot? =
      (resume && phase == .finalizing) ? activeConfigSnapshot : nil

    // 1. Synchronous admission gates (before allocating network or audio resources)
    let live = prepareTranscript(resume: resume)

    if live == nil && lockedResumeSnapshot == nil {
      configStore.reloadIfChanged(notify: true)
      if let cfgError = configStore.lastError {
        showNotice(.configError(cfgError), logCode: "config_parse_error")
        return
      }
    }

    let chosenProvider: TranscriberProvider
    let snapshot: SessionConfigSnapshot
    if let locked = lockedResumeSnapshot {
      chosenProvider = locked.provider
      snapshot = locked
    } else {
      chosenProvider = live?.provider ?? configStore.activeProvider
      snapshot = configStore.sessionSnapshot(for: chosenProvider)
      activeConfigSnapshot = snapshot
    }

    guard live != nil || !snapshot.apiKey.isEmpty else {
      showNotice(.missingKey(chosenProvider))
      return
    }
    let hasMicPermission =
      micAuthorizedOverride?() ?? (AVCaptureDevice.authorizationStatus(for: .audio) == .authorized)
    guard hasMicPermission else {
      micAuthorized = false
      showNotice(.missingMic)
      return
    }

    if !resume {
      hotkeyReducer.clearEscRevocation()
      nextDictationID &+= 1
      activeDictationID = nextDictationID
      focusInvalidated = false
      clipboardBaselineUnavailable = false
      hasFrozenTapBaseline = false
      // Establish in-process clipboard baseline strictly OUTSIDE CGEventTap (Gate 7),
      // and NEVER populate a stale post-release baseline if Fn already released before `begin` ran.
      if hotkeyReducer.logicalPhase != .finalizing {
        let baseline = clipboard.currentChangeCount()
        guard beginStillValid() else { return }
        if hotkeyReducer.logicalPhase != .finalizing {
          hotkeyReducer.updateInProcessClipboardBaseline(baseline)
        }
      }
    }
    // Note: on `resume`, NEVER overwrite an already-established `inProcessClipboardBaseline`
    // with a post-edge pasteboard read (Gate 7)!

    // 2. Immediately acquire warm candidate (only if live config still allows prewarm) OR kick off
    //    cold connection on background executor BEFORE Focus capture and Audio startup.
    let leasedWarm: (client: any LiveTranscriber, wasReady: Bool)? = {
      guard live == nil, configStore.lastError == nil, configStore.prewarmEnabled else {
        return nil
      }
      return prewarmer.acquireStandby(for: snapshot)
    }()
    let client =
      live
      ?? leasedWarm?.client
      ?? TranscriberFactory.make(
        provider: snapshot.provider,
        model: snapshot.model,
        endpoint: snapshot.endpoint
      )

    let traceID = metrics.beginTrace(
      provider: chosenProvider,
      warmHit: leasedWarm?.wasReady == true,
      fnEdge: fnEdge
    )
    activeTraceID = traceID
    metrics.update(traceID) { $0.effectStart = .now }
    client.attachMetrics(metrics, traceID: traceID)

    if live == nil {
      attach(client)
      sessionStartedAt = Date()
      if leasedWarm == nil {
        let apiKey = snapshot.apiKey
        Task { @MainActor [weak self, weak client] in
          guard let self, let client, self.shouldRunClient(client) else { return }
          await client.run(key: apiKey)
        }
      } else if leasedWarm?.wasReady == true {
        metrics.update(traceID) {
          $0.networkStart = .now
          $0.transportReady = .now
        }
      }
    }

    // 3. Focus ownership resolution (Gate 1):
    //    - From production tap with valid press-edge observer credential: async off-MainActor
    //      batched AX capture fenced by `(generation, pressPid, pressFocusSeq)` + sticky invalidation.
    //    - From production tap WITHOUT full observer subscription: stay conservatively `.awaitingCopy`
    //      (NEVER upgrade via post-press AX query!).
    //    - From direct synchronous API/unit tests (`pressCredential == nil`): synchronous capture.
    if !resume {
      if let cred = pressCredential {
        if !cred.observerFullySubscribed || cred.pid <= 0
          || focusMonitor.observedPid != cred.pid
          || focusMonitor.focusEventSeq != cred.focusEventSeq
        {
          focus = nil
          focusInvalidated = true
        } else {
          focus = nil
          let capturedGen = generation
          let expectedPid = cred.pid
          let expectedSeq = cred.focusEventSeq
          let bundleID = NSWorkspace.shared.frontmostApplication?.bundleIdentifier
          FocusSnapshot.captureAsync(pid: expectedPid, bundleID: bundleID) { [weak self] captured in
            guard let self else { return }
            guard self.generation == capturedGen, self.phase.isActiveSession else { return }
            guard !self.focusInvalidated,
              self.focusMonitor.observedPid == expectedPid,
              self.focusMonitor.focusEventSeq == expectedSeq,
              NSWorkspace.shared.frontmostApplication?.processIdentifier == expectedPid,
              !IsSecureEventInputEnabled()
            else {
              self.focusInvalidated = true
              self.focus = nil
              self.clipboardRoute = true
              return
            }
            self.focus = captured
            self.clipboardRoute = (captured == nil)
          }
        }
      } else {
        focus = FocusSnapshot.current()
        guard beginStillValid() else {
          teardown(discardAudio: true)
          return
        }
      }
    }

    batchStateUpdate {
      clipboardRoute = (focus == nil) || focusInvalidated
      phase = .listening
      handsFree = false
      lastError = nil
    }
    // `batchStateUpdate` synchronously fires `onStateChange?()`; re-verify ownership so a
    // reentrant `cancel()`, `finish()`, or newer `begin()` inside `onStateChange` NEVER creates
    // an orphan `AudioCapture`, installs a stale router, or tears down a newer session (Gate 3/G7)!
    guard beginStillValid(), phase == .listening, let activeClient = session else { return }

    // 4. Start audio capture asynchronously on `AudioCapture.controlQueue` feeding PCM directly
    //    into `AudioStreamRouter` -> `TranscriberIngress` (zero MainActor hop for audio bytes!).
    //    Preserve the shared `audioRouter` instance when resuming an OpenAI stream (`live != nil`)
    //    or after a synchronous pre-send failover so deferred `controlQueue` resume & failover
    //    share one atomic sink owner (G3/G6).
    if live == nil && activeClient === client {
      nextSessionID &+= 1
      let routerSessionID = nextSessionID
      pendingControlQueueOpsOnCurrentRouter = 0
      audioRouter = AudioStreamRouter(sink: activeClient.ingressSink, sessionID: routerSessionID)
    } else if audioRouter.currentSink() !== activeClient.ingressSink {
      nextSessionID &+= 1
      audioRouter.switchSink(to: activeClient.ingressSink, sessionID: nextSessionID)
    }

    if audioCaptureEnabled {
      let audio = AudioCapture(router: audioRouter)
      capture = audio
      captureDictationID[audio.captureID] = activeDictationID

      let capturedGen = generation
      let sampleRate = activeClient.sampleRate
      let deviceQuery = configStore.inputDeviceQuery
      let voiceThreshold = 0.012
      let metricsRef = self.metrics

      audio.startAsync(
        sampleRate: sampleRate,
        deviceQuery: deviceQuery,
        voiceThreshold: voiceThreshold,
        shouldProceed: { [weak audio] in
          audio?.router.currentSink() != nil
        },
        onTapEntry: { frameLength in
          metricsRef.recordTapFrame(traceID, frameLength: frameLength)
        },
        onLevel: { [weak self, weak audio] rms, _ in
          let voiceAt = rms > voiceThreshold ? Date() : nil
          let nowInstant = ContinuousClock.now
          DispatchQueue.main.async {
            guard let self, let audio else { return }
            if let voiceAt, self.generation == capturedGen, self.phase.isActiveSession {
              if voiceAt > self.lastVoice { self.lastVoice = voiceAt }
            }
            guard self.capture === audio, self.phase == .listening else { return }
            // Throttle visual level updates lightly while preserving every voice timestamp above.
            if self.lastHUDLevelUpdate.duration(to: nowInstant) >= .milliseconds(14) || voiceAt != nil
            {
              self.lastHUDLevelUpdate = nowInstant
              let scaled = min(1.0, rms * 10.5)
              self.level = self.level * 0.30 + scaled * 0.70
              self.panel?.updateAudioLevel(self.level)
            }
          }
        },
        onCaptureError: { [weak self] cid, reason in
          DispatchQueue.main.async {
            MainActor.assumeIsolated {
              self?.reportCaptureError(captureID: cid, reason: reason, logCode: "audio_resampler_error")
            }
          }
        },
        completion: { [weak self, weak audio] result in
          DispatchQueue.main.async {
            guard let self, let audio else { return }
            guard self.generation == capturedGen, self.capture === audio else { return }
            switch result {
            case .success:
              self.metrics.update(traceID) { $0.audioStartDone = .now }
            case .failure(let error):
              self.handleSessionFailure(error.localizedDescription, logCode: "audio_start_error")
            }
          }
        }
      )
    }

    // Delay HUD appearance by 95ms so fast Fn+Arrow / Fn+Delete combos never flash.
    let token = generation
    DispatchQueue.main.asyncAfter(deadline: .now() + 0.095) { [weak self] in
      guard let self, self.generation == token, self.phase == .listening else { return }
      self.playStartCueIfNeeded(forGeneration: token)
      self.showCapsule()
    }
  }

  private func playSound(_ cue: SoundCue) {
    onSoundCueForTesting?(cue)
    SoundEffects.shared.play(cue, enabled: soundEnabled)
  }

  private func playStartCueIfNeeded(forGeneration token: Int) {
    guard generation == token, startCuePlayedGeneration != token else { return }
    startCuePlayedGeneration = token
    playSound(.start)
  }

  /// Routes tap/drain conversion errors by `captureID -> dictationID` so failures detected right
  /// before/during `finish()` (`capture = nil`) or `resume` (`generation += 1`) are NEVER dropped,
  /// while errors from explicitly cancelled dictations are safely discarded (Gate 3).
  func reportCaptureError(captureID: UInt64, reason: String, logCode: String = "audio_resampler_error") {
    guard let dictID = captureDictationID.removeValue(forKey: captureID),
      dictID == activeDictationID,
      phase.isActiveSession || activeDeliveryID != nil
    else { return }
    handleSessionFailure(reason, logCode: logCode)
  }

  /// Test helper registering a captureID against the active dictation for deterministic boundary tests.
  func registerCaptureForActiveDictation(_ captureID: UInt64) {
    if activeDictationID == 0 {
      nextDictationID &+= 1
      activeDictationID = nextDictationID
    }
    captureDictationID[captureID] = activeDictationID
  }

  func attach(_ client: any LiveTranscriber) {
    session = client

    client.onEndSent = { [weak self, weak client] in
      guard let self, let client, self.session === client, self.phase == .finalizing,
        !self.hotkeyReducer.turnRevokedByEsc, !self.isResumePending,
        self.hasPublishedCurrentFinalizingEOS(on: client)
      else { return }
      self.cancelEOSSendTimeout()
      let token = self.generation
      if self.tailConfirmed && !client.hasPendingCommittedItems {
        self.scheduleSettleDelivery(for: client, delay: 0.18)
      }
      // Natural convergence cap: 1.5s after end-of-stream marker (preserved per Gate 5 / Point 7).
      self.observationDeadlineWorkItem?.cancel()
      let deadline = DispatchWorkItem { [weak self, weak client] in
        MainActor.assumeIsolated {
          guard let self, let client, self.session === client, self.generation == token,
            self.phase == .finalizing, !self.hotkeyReducer.turnRevokedByEsc, !self.isResumePending
          else { return }
          self.concludeObservation()
        }
      }
      self.observationDeadlineWorkItem = deadline
      DispatchQueue.main.asyncAfter(deadline: .now() + 1.5, execute: deadline)
    }

    client.onEvent = { [weak self, weak client] event in
      guard let self, let client, self.session === client else { return }
      switch event {
      case .ready:
        self.metrics.update(self.activeTraceID) {
          if $0.transportReady == nil { $0.transportReady = .now }
        }

      case .transcript(let text):
        self.lastConfirmation = Date()
        self.currentClientReceivedTranscript = true
        self.currentSessionText = text
        self.currentObservationRevision &+= 1
        // New text arrived on the current segment: revoke any earlier soft-settle convergence wait
        // so an older draining segment finishing cannot truncate subsequent tail updates (Gate 3/G5).
        if let wait = self.pendingFinalConvergence, !wait.isHardDeadline {
          self.pendingFinalConvergence = nil
        }
        self.transcript = self.composedTranscript()
        if !text.isEmpty {
          self.metrics.update(self.activeTraceID) {
            let now = ContinuousClock.now
            if $0.firstTranscript == nil { $0.firstTranscript = now }
            $0.finalTranscript = now
          }
        }
        if self.phase == .finalizing && self.hasPublishedCurrentFinalizingEOS(on: client)
          && !self.hotkeyReducer.turnRevokedByEsc && !self.isResumePending
        {
          if client.hasPendingCommittedItems
            || self.transcript.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
          {
            self.settleWorkItem?.cancel()
            self.settleWorkItem = nil
          } else {
            self.scheduleSettleDelivery(for: client, delay: 0.22)
          }
        }

      case .completed(let correlated):
        self.metrics.update(self.activeTraceID) { $0.completedEvent = .now }
        guard self.phase == .finalizing && self.hasPublishedCurrentFinalizingEOS(on: client)
          && !self.hotkeyReducer.turnRevokedByEsc && !self.isResumePending
        else { return }
        if correlated {
          // Unambiguously server-correlated completion (OpenAI `committed` `item_id` match with
          // all earlier committed & delta items completed): deliver immediately (0ms fast path, Gate 5).
          self.deliver(fromSoftObservation: false)
        } else if client.hasPendingCommittedItems {
          // Explicitly known committed predecessor item(s) or streaming deltas are still pending:
          // invalidate any soft-settle timer/wait and wait within the 1.5s bounded window (Gate 5).
          self.currentObservationRevision &+= 1
          if let wait = self.pendingFinalConvergence, !wait.isHardDeadline {
            self.pendingFinalConvergence = nil
          }
          self.settleWorkItem?.cancel()
          self.settleWorkItem = nil
        } else {
          // Uncorrelated boolean / multi-item signal: observation progress ONLY — never truncate
          // late tail text or a second item in the same commit; honor 180/220/1500ms windows (Gate 5).
          if !self.transcript.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            self.scheduleSettleDelivery(for: client, delay: 0.22)
          }
        }

      case .error(let reason):
        let logCode = client.lastFailure?.logCode ?? "transport_error"
        if let failure = client.lastFailure {
          self.prewarmer.recordFailure(failure)
        }
        if self.attemptPreSendFailover(from: client) {
          return
        }
        self.handleSessionFailure(reason, logCode: logCode)
      }
    }
  }

  /// Gate 6: One-shot transparent cold reconnect strictly BEFORE any audio frame was attempted on
  /// the wire (`audioSendAttempted == false`), atomically transferring exact ordered commands & cycle state.
  private func attemptPreSendFailover(from failedClient: any LiveTranscriber) -> Bool {
    guard phase.isActiveSession,
      !retriedCurrentSession,
      !currentClientReceivedTranscript,
      !failedClient.audioSendAttempted,
      !failedClient.hasWireSentEOS(forSealID: activeFinalizingSealID),
      let failure = failedClient.lastFailure,
      failure.isRetryableBeforeAudioSend,
      let snapshot = activeConfigSnapshot,
      !snapshot.apiKey.isEmpty
    else { return false }

    let replacement = TranscriberFactory.make(
      provider: snapshot.provider,
      model: snapshot.model,
      endpoint: snapshot.endpoint
    )
    replacement.attachMetrics(metrics, traceID: activeTraceID)
    nextSessionID &+= 1
    let replacementSessionID = nextSessionID
    let shouldSealNowIfNoPendingDrain = (phase == .finalizing && pendingSealCount == 0)

    let switched: Bool
    if let oldSink = failedClient.ingressSink, let newSink = replacement.ingressSink {
      switched = audioRouter.atomicallyTransferAndSwitch(
        from: oldSink,
        to: newSink,
        sessionID: replacementSessionID,
        sealIfNoPendingDrain: shouldSealNowIfNoPendingDrain,
        fallbackSealID: activeFinalizingSealID
      )
    } else if let transfer = failedClient.extractUnattemptedPending() {
      switched = replacement.importUnattemptedTransfer(
        transfer,
        forceSealIfOpen: shouldSealNowIfNoPendingDrain,
        fallbackSealID: activeFinalizingSealID
      )
      if switched {
        audioRouter.switchSink(to: replacement.ingressSink, sessionID: replacementSessionID)
      }
    } else {
      switched = false
    }
    guard switched else { return false }

    retriedCurrentSession = true
    metrics.update(activeTraceID) { $0.retriedBeforeSend = true }

    // Fence old client callbacks before closing it so late errors cannot affect replacement.
    failedClient.onEvent = { _ in }
    failedClient.onEndSent = {}
    failedClient.close()

    attach(replacement)

    let apiKey = snapshot.apiKey
    Task { @MainActor [weak self, weak replacement] in
      guard let self, let replacement, self.shouldRunClient(replacement) else { return }
      await replacement.run(key: apiKey)
    }
    return true
  }

  // MARK: - Ordered Draining Segments (Gate 3)
  private func retireClientForNewSegment(
    _ oldClient: any LiveTranscriber,
    currentText: String,
    pendingExternalSeal: Bool,
    sealID: UInt64 = 0
  ) {
    // Detach trace telemetry from retired segment so its intermediate EOS can never overwrite
    // the active segment's final post-release `releaseToEosSentMs` (Workstream 7).
    oldClient.attachMetrics(nil, traceID: 0)

    if !pendingExternalSeal && oldClient.isUntouchedEmpty {
      // Truly untouched empty client (never admitted audio, zero pending commands including .seal,
      // and no in-flight capture converter drain): close synchronously immediately (`StreamingTests:251-295`).
      oldClient.onEvent = { _ in }
      oldClient.onEndSent = {}
      oldClient.close()
      if !currentText.isEmpty {
        prefix += currentText
      }
      return
    }

    let segIndex = nextSegmentIndex
    nextSegmentIndex += 1
    let segment = DrainingSegment(
      index: segIndex, client: oldClient, initialText: currentText, sealID: sealID)
    drainingSegments.append(segment)

    oldClient.onEvent = { [weak self, weak segment] event in
      guard let self, let segment, !segment.settled else { return }
      switch event {
      case .transcript(let text):
        segment.text = text
        self.transcript = self.composedTranscript()
        if self.hasPublishedSeal(segment.sealID, on: segment.client) {
          self.scheduleSegmentSettle(segment, delay: 0.22)
        }
      case .completed(let correlated):
        if correlated && self.hasPublishedSeal(segment.sealID, on: segment.client) {
          self.settleDrainingSegment(segment)
        } else if self.hasPublishedSeal(segment.sealID, on: segment.client)
          && !segment.text.isEmpty
        {
          self.scheduleSegmentSettle(segment, delay: 0.22)
        }
      case .error(let reason):
        let logCode = segment.client.lastFailure?.logCode ?? "retired_segment_error"
        if !segment.client.hasWireSentEOS(forSealID: segment.sealID)
          || (segment.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            && segment.client.hasEverAdmittedAudio)
        {
          // EOS never transmitted (or admitted audio failed before any transcript): surface explicit
          // failure & preserve partial text rather than pretending this segment succeeded (Gate 3)!
          self.failRetiredSegment(segment, reason: reason, logCode: logCode)
        } else {
          // EOS was sent on wire and confirmed text was already received; settle cleanly.
          self.settleDrainingSegment(segment)
        }
      case .ready:
        break
      }
    }

    oldClient.onEndSent = { [weak self, weak segment] in
      guard let self, let segment, !segment.settled else { return }
      guard self.hasPublishedSeal(segment.sealID, on: segment.client) else {
        return
      }
      segment.sendTimeoutWork?.cancel()
      segment.sendTimeoutWork = nil
      // Post-EOS tail observation window starts strictly AFTER EOS is published on MainActor (Gate 3).
      self.armSegmentObservationDeadline(segment, duration: 1.5)
      if !segment.text.isEmpty {
        self.scheduleSegmentSettle(segment, delay: 0.22)
      }
    }

    if pendingExternalSeal {
      // Active capture's `sealAndStopAsync` is still draining converter residual samples into
      // `oldClient` and will enqueue `.seal` strictly after the last residual chunk (Gate 3).
      armSegmentSendTimeout(segment)
    } else if !oldClient.ending {
      oldClient.finish(sealID: sealID)
      armSegmentSendTimeout(segment)
    } else if hasPublishedSeal(sealID, on: oldClient) {
      armSegmentObservationDeadline(segment, duration: 1.5)
      if !segment.text.isEmpty {
        scheduleSegmentSettle(segment, delay: 0.22)
      }
    } else {
      // Wait for wire EOS transmission (up to `segmentSendTimeout`) rather than prematurely
      // closing the retired segment before setupComplete / PCM / EOS finish!
      armSegmentSendTimeout(segment)
    }
  }

  private func armSegmentSendTimeout(_ segment: DrainingSegment) {
    segment.sendTimeoutWork?.cancel()
    let timeout = segmentSendTimeout
    let work = DispatchWorkItem { [weak self, weak segment] in
      MainActor.assumeIsolated {
        guard let self, let segment, !segment.settled,
          !segment.client.hasWireSentEOS(forSealID: segment.sealID)
        else { return }
        self.failRetiredSegment(segment, reason: "连接超时", logCode: "retired_segment_eos_timeout")
      }
    }
    segment.sendTimeoutWork = work
    DispatchQueue.main.asyncAfter(deadline: .now() + timeout, execute: work)
  }

  private func failRetiredSegment(_ segment: DrainingSegment, reason: String, logCode: String) {
    guard !segment.settled else { return }
    segment.settled = true
    segment.cancelTimers()
    segment.client.onEvent = { _ in }
    segment.client.onEndSent = {}
    segment.client.close()
    // Retain any already-received text into `transcript` before surfacing explicit failure.
    transcript = composedTranscript()
    handleSessionFailure(reason, logCode: logCode)
  }

  private func armSegmentObservationDeadline(
    _ segment: DrainingSegment, duration: TimeInterval = 1.5
  ) {
    segment.deadlineWork?.cancel()
    let work = DispatchWorkItem { [weak self, weak segment] in
      MainActor.assumeIsolated {
        guard let self, let segment, !segment.settled else { return }
        self.settleDrainingSegment(segment)
      }
    }
    segment.deadlineWork = work
    DispatchQueue.main.asyncAfter(deadline: .now() + duration, execute: work)
  }

  private func scheduleSegmentSettle(_ segment: DrainingSegment, delay: TimeInterval) {
    segment.settleWork?.cancel()
    let work = DispatchWorkItem { [weak self, weak segment] in
      MainActor.assumeIsolated {
        guard let self, let segment, !segment.settled else { return }
        self.settleDrainingSegment(segment)
      }
    }
    segment.settleWork = work
    DispatchQueue.main.asyncAfter(deadline: .now() + delay, execute: work)
  }

  private func settleDrainingSegment(_ segment: DrainingSegment) {
    guard !segment.settled else { return }
    segment.settled = true
    segment.cancelTimers()
    segment.client.onEvent = { _ in }
    segment.client.onEndSent = {}
    segment.client.close()

    // Collapse settled leading segments in strict source order into `prefix` once.
    while let first = drainingSegments.first, first.settled {
      prefix += first.text
      drainingSegments.removeFirst()
    }
    transcript = composedTranscript()

    // Only conclude the turn when ALL retired segments have converged AND the convergence wait
    // belongs to THIS exact `(generation, session)` AND either the 1.5s hard deadline fired or no
    // newer observation progress (transcript or short-settle restart) occurred on current segment (G3/G5)!
    if drainingSegments.isEmpty,
      let wait = pendingFinalConvergence,
      wait.generation == generation,
      wait.sessionID == session.map(ObjectIdentifier.init),
      wait.isHardDeadline || wait.observationRevision == currentObservationRevision,
      phase == .finalizing,
      !hotkeyReducer.turnRevokedByEsc,
      !isResumePending
    {
      pendingFinalConvergence = nil
      if wait.isHardDeadline {
        concludeObservation()
      } else if !transcript.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
        deliver()
      }
    }
  }

  private func discardAllDrainingSegments() {
    pendingFinalConvergence = nil
    for seg in drainingSegments {
      seg.settled = true
      seg.cancelTimers()
      seg.client.onEvent = { _ in }
      seg.client.onEndSent = {}
      seg.client.close()
    }
    drainingSegments.removeAll()
  }

  private func composedTranscript() -> String {
    if drainingSegments.isEmpty {
      return prefix + currentSessionText
    }
    var combined = prefix
    for seg in drainingSegments {
      combined += seg.text
    }
    combined += currentSessionText
    return combined
  }

  private var tailConfirmed: Bool {
    !transcript.isEmpty && lastConfirmation >= lastVoice
  }

  func concludeObservation() {
    guard phase == .finalizing, !hotkeyReducer.turnRevokedByEsc, !isResumePending else { return }
    // If a pre-post soft delivery currently owns `activeDeliveryID`, latch this one-shot hard
    // deadline so if that soft delivery aborts on observation-revision superseding it immediately
    // concludes once instead of losing the deadline forever (Gate 5).
    if activeDeliveryID != nil {
      deferredHardDeadline = (
        generation: generation,
        sessionID: session.map(ObjectIdentifier.init)
      )
      return
    }
    deferredHardDeadline = nil
    // Unify non-empty, empty-speech, and silence outcomes strictly AFTER all retired segments
    // finish their bounded send + tail-convergence lifecycle (Gate 3).
    if !drainingSegments.isEmpty {
      pendingFinalConvergence = PendingDeliveryWait(
        generation: generation,
        sessionID: session.map(ObjectIdentifier.init),
        observationRevision: currentObservationRevision,
        isHardDeadline: true
      )
      return
    }
    pendingFinalConvergence = nil
    let trimmed = transcript.trimmingCharacters(in: .whitespacesAndNewlines)
    if !trimmed.isEmpty {
      // Hard 1.5s deadline already fired: freeze delivery against further soft-observation superseding.
      deliver(fromSoftObservation: false)
    } else if lastVoice == .distantPast {
      cancel()
    } else {
      finishEmpty()
    }
  }

  private func scheduleSettleDelivery(for client: any LiveTranscriber, delay: TimeInterval) {
    // Any restart of the short observation window (e.g. `.transcript` or uncorrelated
    // `.completed(false)`) invalidates prior soft-settle draining waits while preserving a
    // already-fired 1.5s hard deadline (Gate 3/G5).
    currentObservationRevision &+= 1
    if let wait = pendingFinalConvergence, !wait.isHardDeadline {
      pendingFinalConvergence = nil
    }
    settleWorkItem?.cancel()
    let work = DispatchWorkItem { [weak self, weak client] in
      MainActor.assumeIsolated {
        guard let self, let client, self.session === client, self.phase == .finalizing,
          !self.hotkeyReducer.turnRevokedByEsc, !self.isResumePending,
          !client.hasPendingCommittedItems
        else {
          return
        }
        if !self.transcript.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
          self.deliver()
        }
      }
    }
    settleWorkItem = work
    DispatchQueue.main.asyncAfter(deadline: .now() + delay, execute: work)
  }

  // MARK: - Focus Tracking & Sticky Invalidation (Gate 1)
  private func invalidateFocusForCurrentSession() {
    focusInvalidated = true
    focus = nil
    clipboardRoute = true
  }

  func applicationActivated(_ pid: pid_t) {
    // Advance observer sequence on EVERY frontmost PID change, including Murmur itself,
    // so pressing Fn while Murmur is frontmost NEVER inherits a stale external credential (Gate 1).
    focusMonitor.handleApplicationActivated(pid: pid)
    guard phase.isActiveSession || activeDeliveryID != nil else { return }
    // Sticky invalidation on ANY switch away from the locked target app — including switching to
    // Murmur itself (`A -> Murmur -> A`), since CapsulePanel is `.nonactivatingPanel` and only
    // genuine app activation fires `didActivateApplicationNotification` (Gate 1)!
    if let focus, pid == focus.app { return }
    invalidateFocusForCurrentSession()
  }

  func checkFocus() {
    guard phase.isActiveSession, let focus else { return }
    if !focus.matches() {
      invalidateFocusForCurrentSession()
    }
  }

  // MARK: - Finish / Seal-Then-EOS (Gates 3 & 7)
  func finish(
    frozenClipboardBaseline: Int? = nil,
    baselineUnavailable: Bool = false,
    fnRelease: ContinuousClock.Instant = .now
  ) {
    guard phase == .listening else { return }
    let myCancelEpoch = cancelEpoch
    let myBeginEpoch = beginEpoch
    let myAbortEpoch = hotkeyReducer.abortEpoch
    let traceID = activeTraceID
    metrics.update(traceID) {
      $0.fnRelease = fnRelease
      $0.sealRequested = .now
      // Clear any stale intermediate EOS stamps so post-release EOS metrics strictly belong to
      // this final seal (Workstream 7).
      $0.eosInFlight = nil
      $0.eosSent = nil
    }

    // Gate 7: Lock clipboard baseline cleanly without touching NSPasteboard inside CGEventTap.
    if baselineUnavailable {
      clipboardBaselineUnavailable = true
      hasFrozenTapBaseline = false
      hotkeyReducer.updateInProcessClipboardBaseline(nil)
    } else if let frozen = frozenClipboardBaseline {
      hasFrozenTapBaseline = true
      closingCount = frozen
    } else {
      hasFrozenTapBaseline = false
      let count = clipboard.currentChangeCount()
      guard cancelEpoch == myCancelEpoch, beginEpoch == myBeginEpoch,
        hotkeyReducer.abortEpoch == myAbortEpoch, phase == .listening
      else { return }
      closingCount = count
    }

    verifiedSelfRestoreBaseline = nil
    deferredHardDeadline = nil

    // Anchor the immutable EOS send deadline strictly at the physical `fnRelease` edge (never
    // shifted later by paused effect dispatch or synchronous notifications) and arm it BEFORE
    // synchronous `onStateChange?()` runs so even a pre-send failover inside `onStateChange`
    // inherits the exact same absolute deadline (Gate 3/G6).
    let eosDeadline = fnRelease.advanced(
      by: .milliseconds(Int((eosSendTimeout * 1000.0).rounded())))

    // Claim the current capture, client, and generation BEFORE synchronous `onStateChange?()`
    // fires on `.finalizing`, and execute seal/EOS + watchdog arming inside `batchStateUpdate`
    // (while `phase` is already `.finalizing` and before `onStateChange?()` runs) so a reentrant
    // `begin(resume: true)` inside `onStateChange` sees the old segment already sealed/draining
    // and NEVER gets its fresh stream sealed or its new capture stolen (Gate 3)!
    let activeCapture = capture
    capture = nil
    let activeClient = session
    let token = generation
    nextSealID &+= 1
    let sealID = nextSealID
    activeFinalizingSealID = sealID

    batchStateUpdate {
      phase = .finalizing
      level = 0
      if let activeCapture {
        // Lossless seal-then-EOS on `AudioCapture.controlQueue` (Gate 3): stops hardware I/O, waits
        // for in-flight tap, drains converter `.endOfStream`, then enqueues `.seal` into SAME FIFO!
        let metricsRef = self.metrics
        pendingSealCount += 1
        activeCapture.sealAndStopAsync(
          sealID: sealID,
          onAudioIOStopped: { [weak self] finalLastVoice in
            metricsRef.update(traceID) { $0.audioIOStopped = .now }
            if let finalLastVoice {
              DispatchQueue.main.async {
                MainActor.assumeIsolated {
                  guard let self, self.generation == token else { return }
                  if finalLastVoice > self.lastVoice {
                    self.lastVoice = finalLastVoice
                  }
                }
              }
            }
          },
          onDrainError: { [weak self] cid, reason in
            DispatchQueue.main.async {
              MainActor.assumeIsolated {
                self?.reportCaptureError(captureID: cid, reason: reason, logCode: "audio_drain_error")
              }
            }
          },
          onSealed: { [weak self] cid, terminalError in
            DispatchQueue.main.async {
              MainActor.assumeIsolated {
                guard let self else { return }
                self.pendingSealCount = max(0, self.pendingSealCount - 1)
                if let terminalError {
                  self.reportCaptureError(
                    captureID: cid, reason: terminalError, logCode: "audio_conversion_error")
                  return
                }
                self.captureDictationID.removeValue(forKey: cid)
                // Play stop cue strictly AFTER hardware I/O has stopped and `.seal` is queued
                // so the cue can never bleed into tail PCM (Gate 3).
                if self.generation == token && self.phase == .finalizing {
                  self.playSound(.stop)
                }
              }
            }
          }
        )
      } else if let activeClient {
        if pendingControlQueueOpsOnCurrentRouter > 0 && activeClient.ingressSink != nil {
          // A deferred OpenAI `resumeCurrentSink()` is still queued on `AudioCapture.controlQueue`
          // for `audioRouter`: enqueue this seal behind it on the SAME shared router so it executes
          // strictly after cycle increment AND follows any pre-send failover (Gates 3 & 6)!
          let sharedRouter = audioRouter
          pendingSealCount += 1
          pendingControlQueueOpsOnCurrentRouter += 1
          AudioCapture.controlQueue.async { [weak self] in
            sharedRouter.sealCurrentSink(sealID: sealID)
            DispatchQueue.main.async {
              MainActor.assumeIsolated {
                guard let self else { return }
                self.pendingSealCount = max(0, self.pendingSealCount - 1)
                if self.audioRouter === sharedRouter {
                  self.pendingControlQueueOpsOnCurrentRouter = max(
                    0, self.pendingControlQueueOpsOnCurrentRouter - 1)
                }
              }
            }
          }
        } else {
          // Headless finish (e.g., `StreamingTests:123-135, 369-379`): seal claimed client directly.
          activeClient.finish(sealID: sealID)
        }
      }
      armEOSSendTimeout(
        generation: token,
        cancelEpoch: myCancelEpoch,
        beginEpoch: myBeginEpoch,
        sealID: sealID,
        deadline: eosDeadline
      )
    }

    // Only touch UI / stop cue if this exact finalizing turn was NOT reentrantly resumed or
    // cancelled inside synchronous `onStateChange?()`! (Note: a pre-send failover inside
    // `onStateChange` keeps the same `token`/`cancelEpoch`/`beginEpoch` and inherits the armed
    // `eosSendTimeoutTimer` above!)
    guard phase == .finalizing, generation == token,
      cancelEpoch == myCancelEpoch, beginEpoch == myBeginEpoch
    else { return }

    panel?.updateAudioLevel(0)
    if activeCapture == nil {
      playSound(.stop)
    }
  }

  // MARK: - Single-Owner Delivery Transaction (Gate 2)
  func deliver(fromSoftObservation: Bool = true) {
    // Gate 2 & Gate 7: Single-owner delivery transaction; synchronously abort if Esc revoked,
    // Fn resume pending, or engine already entered listening/delivering.
    guard activeDeliveryID == nil, phase != .delivering, phase != .listening,
      !hotkeyReducer.turnRevokedByEsc, !isResumePending
    else {
      return
    }

    // Gate 3: If an older retired Gemini segment is still finishing its bounded send/tail window,
    // bind wait intent to THIS exact `(generation, session, observationRevision)` so neither old
    // segments nor subsequent observation progress can close the turn prematurely!
    if !drainingSegments.isEmpty && phase == .finalizing {
      let existingHardDeadline =
        pendingFinalConvergence?.generation == generation
        && pendingFinalConvergence?.sessionID == session.map(ObjectIdentifier.init)
        && pendingFinalConvergence?.isHardDeadline == true
      pendingFinalConvergence = PendingDeliveryWait(
        generation: generation,
        sessionID: session.map(ObjectIdentifier.init),
        observationRevision: currentObservationRevision,
        isHardDeadline: existingHardDeadline || !fromSoftObservation
      )
      return
    }
    pendingFinalConvergence = nil

    // Cancel the current soft settle timer, while KEEPING `observationDeadlineWorkItem` alive
    // until paste/teardown commits so an aborted soft delivery never loses the 1.5s hard deadline!
    settleWorkItem?.cancel()
    settleWorkItem = nil

    let text = transcript.trimmingCharacters(in: .whitespacesAndNewlines)
    guard !text.isEmpty else {
      if lastVoice == .distantPast {
        cancel()
      } else {
        finishEmpty()
      }
      return
    }

    nextDeliveryID &+= 1
    let deliveryID = nextDeliveryID
    activeDeliveryID = deliveryID
    // Soft-observation deliveries bind to the exact `currentObservationRevision` before paste so
    // any late tail text arriving during pre-post IPC aborts stale paste and reconverges (Gate 3/G5).
    // Hard-deadline / server-correlated deliveries freeze their captured text (`nil` revision check).
    let expectedObsRevision: UInt64? = fromSoftObservation ? currentObservationRevision : nil
    metrics.update(activeTraceID) { $0.deliveryStarted = .now }

    // Gate 7: If tap released before a valid baseline existed, or focus was invalidated,
    // route conservatively to `.awaitingCopy` without touching clipboard.
    guard !clipboardBaselineUnavailable, !focusInvalidated, let focus else {
      activeDeliveryID = nil
      enterAwaitingCopy(text, fromSuccess: true)
      return
    }

    // Every potentially reentrant external IPC call below strictly follows:
    //   1. Execute IPC and store result locally
    //   2. Check `guard ownsDelivery(deliveryID, expectedObservationRevision: expectedObsRevision)`
    //      — if revoked, resumed, or superseded by newer soft observation, release ONLY this ID
    //        & restore owned board
    //   3. Evaluate result and proceed or fallback cleanly.
    let deliveryGeneration = generation
    let baseClosingCount = closingCount
    let expectedBoardCount = effectiveExpectedClipboardCount()

    let initialCount = clipboard.currentChangeCount()
    guard ownsDelivery(deliveryID, expectedObservationRevision: expectedObsRevision) else {
      abortPrePostDeliveryIfStillMine(deliveryID)
      return
    }
    guard expectedBoardCount == initialCount else {
      activeDeliveryID = nil
      enterAwaitingCopy(text, fromSuccess: true)
      return
    }

    // Gate 2 Stage 1: Consolidated single pre-paste check + batched `(AXValue, AXSelectedTextRange)`
    // read (skipping `AXValue` completely for `.blindPaste`).
    let preparedTarget: PreparedPasteTarget?
    if let targetOverride = prepareTargetOverride {
      preparedTarget = targetOverride(focus, text)
    } else if finalVerifyOverride != nil || pasteExecutorOverride != nil {
      let prev = focus.currentAXValue()
      let exp = focus.strategy == .axVerified ? focus.expectedValue(afterInserting: text) : nil
      let normDiff: Bool = {
        guard let prev, let exp else { return false }
        return prev.replacingOccurrences(of: "\r\n", with: "\n")
          != exp.replacingOccurrences(of: "\r\n", with: "\n")
      }()
      preparedTarget = PreparedPasteTarget(
        previousValue: prev, expectedValue: exp, canEarlyRestoreOnExactMatch: normDiff)
    } else {
      preparedTarget = focus.prepareForPaste(inserting: text)
    }
    guard ownsDelivery(deliveryID, expectedObservationRevision: expectedObsRevision) else {
      abortPrePostDeliveryIfStillMine(deliveryID)
      return
    }
    guard let target = preparedTarget,
      focus.strategy == .blindPaste || target.expectedValue != nil
    else {
      activeDeliveryID = nil
      enterAwaitingCopy(text, fromSuccess: true)
      return
    }

    // Gate 2 Stage 2: Read-only clipboard snapshot (no mutation yet!), then ALWAYS verify
    // `ownsDelivery` BEFORE handling failure OR success!
    let clipSnapshot = clipboard.prepareSnapshot(ifUnchangedSince: expectedBoardCount)
    guard ownsDelivery(deliveryID, expectedObservationRevision: expectedObsRevision) else {
      abortPrePostDeliveryIfStillMine(deliveryID)
      return
    }
    guard let clipSnapshot else {
      activeDeliveryID = nil
      enterAwaitingCopy(text, fromSuccess: true)
      return
    }

    let focusStillMatches: Bool
    if let matchOverride = postSnapshotFocusMatchOverride {
      focusStillMatches = matchOverride(focus)
    } else if pasteExecutorOverride != nil {
      focusStillMatches = true
    } else {
      focusStillMatches = focus.matches()
    }
    guard ownsDelivery(deliveryID, expectedObservationRevision: expectedObsRevision) else {
      abortPrePostDeliveryIfStillMine(deliveryID)
      return
    }

    let secureInputNow = IsSecureEventInputEnabled()
    let postSnapshotCount = clipboard.currentChangeCount()
    guard ownsDelivery(deliveryID, expectedObservationRevision: expectedObsRevision) else {
      abortPrePostDeliveryIfStillMine(deliveryID)
      return
    }

    guard !focusInvalidated && self.focus != nil && !secureInputNow
      && postSnapshotCount == expectedBoardCount && focusStillMatches
    else {
      activeDeliveryID = nil
      enterAwaitingCopy(text, fromSuccess: true)
      return
    }

    let pasteGeneration = clipboard.commitWrite(
      text, snapshot: clipSnapshot, expectedChangeCount: expectedBoardCount)
    guard ownsDelivery(deliveryID, expectedObservationRevision: expectedObsRevision) else {
      abortPrePostDeliveryIfStillMine(
        deliveryID,
        unclaimedPasteGeneration: pasteGeneration,
        selfRestoreOriginGeneration: deliveryGeneration,
        selfRestoreBaseClosingCount: baseClosingCount
      )
      return
    }
    guard let pasteGeneration else {
      activeDeliveryID = nil
      enterAwaitingCopy(text, fromSuccess: true)
      return
    }
    pendingPasteGeneration = pasteGeneration

    // Perform final changeCount IPC FIRST, THEN execute the final pure in-memory ownership +
    // observation-revision + sticky focus + Secure Input check strictly BEFORE Cmd+V (zero IPC gap)!
    let prePostCount = clipboard.currentChangeCount()
    guard ownsDelivery(deliveryID, expectedObservationRevision: expectedObsRevision) else {
      abortPrePostDeliveryIfStillMine(
        deliveryID,
        claimedPasteGeneration: pasteGeneration,
        selfRestoreOriginGeneration: deliveryGeneration,
        selfRestoreBaseClosingCount: baseClosingCount
      )
      return
    }
    let prePostFocusSafe = !focusInvalidated && self.focus != nil && !IsSecureEventInputEnabled()
    guard prePostCount == pasteGeneration && prePostFocusSafe else {
      pendingPasteGeneration = nil
      clipboard.restore(ifOwnedBy: pasteGeneration)
      guard ownsDelivery(deliveryID, expectedObservationRevision: expectedObsRevision) else {
        abortPrePostDeliveryIfStillMine(deliveryID)
        return
      }
      activeDeliveryID = nil
      enterAwaitingCopy(text, fromSuccess: true)
      return
    }

    let pasteOK = pasteExecutorOverride?(focus, text) ?? focus.paste()
    // Paste has been attempted: post-paste ownership checks Esc/cancel/resume (NOT soft observation revision).
    guard ownsDelivery(deliveryID) else {
      abortPrePostDeliveryIfStillMine(deliveryID, claimedPasteGeneration: pasteGeneration)
      return
    }
    guard pasteOK else {
      pendingPasteGeneration = nil
      clipboard.restore(ifOwnedBy: pasteGeneration)
      guard ownsDelivery(deliveryID, expectedObservationRevision: expectedObsRevision) else {
        abortPrePostDeliveryIfStillMine(deliveryID)
        return
      }
      activeDeliveryID = nil
      enterAwaitingCopy(text, fromSuccess: true)
      return
    }

    let pasteDispatchedAt = ContinuousClock.now
    transcript = text
    metrics.update(activeTraceID) { $0.pasteDispatched = pasteDispatchedAt }

    // Gate 2: Normal `teardown()` closes capture/session and increments `generation`, WITHOUT
    // revoking `activeDeliveryID` or triggering early clipboard restore!
    teardown(discardAudio: true)
    phase = .delivering

    // Guard against reentrant `cancel()`/`shutdown()` inside synchronous `onStateChange` during `phase = .delivering`.
    guard activeDeliveryID == deliveryID, deliveryID > revokedUpToDeliveryID, phase == .delivering
    else { return }

    // Establish ONE fixed, immutable absolute restoration deadline anchored to `pasteDispatchedAt`
    // (consuming elapsed teardown/UI-notification time so watchdog NEVER exceeds the cap, Gate 2).
    let hardDeadlineMs =
      focus.strategy == .blindPaste
      ? Int(((Self.blindPasteRestoreDelay + Self.finalVerifyBudget) * 1000.0).rounded())
      : Int(((Self.nativePasteMaxRestoreDelay + Self.finalVerifyBudget) * 1000.0).rounded())
    let absoluteHardDeadline = pasteDispatchedAt.advanced(by: .milliseconds(hardDeadlineMs))

    switch focus.strategy {
    case .blindPaste:
      // Keep proven 200 ms compatibility heuristic anchored to `pasteDispatchedAt`.
      scheduleBlindPasteVerify(
        deliveryID: deliveryID,
        pasteGeneration: pasteGeneration,
        focus: focus,
        target: target,
        text: text,
        startedAt: pasteDispatchedAt,
        hardDeadline: absoluteHardDeadline
      )

    case .axVerified:
      // Progressive read-only verification (25 -> 60 -> 110 -> 160 ms, absolute deadline t0 + 160ms).
      // Early restore permitted ONLY on strong exact proof (`prev != expected && cur == expected`, Gate 2).
      let probeOffsetsMs = [25, 60, 110, 160]
      let initialProbeIndex = target.canEarlyRestoreOnExactMatch ? 0 : (probeOffsetsMs.count - 1)
      let deadline = pasteDispatchedAt.advanced(by: .milliseconds(160))
      scheduleNativeProgressiveVerify(
        deliveryID: deliveryID,
        pasteGeneration: pasteGeneration,
        focus: focus,
        target: target,
        text: text,
        probeOffsetsMs: probeOffsetsMs,
        probeIndex: initialProbeIndex,
        startedAt: pasteDispatchedAt,
        deadline: deadline,
        hardDeadline: absoluteHardDeadline
      )
    }

    // Arm the single watchdog strictly against `absoluteHardDeadline` (remaining time only!).
    armDeliveryHardDeadline(
      deliveryID: deliveryID,
      pasteGeneration: pasteGeneration,
      text: text,
      deadline: absoluteHardDeadline
    )
  }

  private func scheduleBlindPasteVerify(
    deliveryID: UInt64,
    pasteGeneration: Int,
    focus: FocusSnapshot,
    target: PreparedPasteTarget,
    text: String,
    startedAt: ContinuousClock.Instant,
    hardDeadline: ContinuousClock.Instant
  ) {
    let targetInstant = startedAt.advanced(
      by: .milliseconds(Int((Self.blindPasteRestoreDelay * 1000.0).rounded())))
    let delaySec = max(0.0, Self.remainingSeconds(until: targetInstant))
    deliveryTimerWork?.cancel()
    let work = DispatchWorkItem { [weak self] in
      MainActor.assumeIsolated {
        guard let self, self.activeDeliveryID == deliveryID,
          deliveryID > self.revokedUpToDeliveryID, self.phase == .delivering
        else {
          // Stale or cancelled delivery — exit silently (never call enterAwaitingCopy, Gate 2)!
          return
        }
        if let override = self.finalVerifyOverride {
          let verified = override(focus, target, text)
          self.finishDeliveryVerification(
            deliveryID: deliveryID,
            pasteGeneration: pasteGeneration,
            verified: verified,
            text: text,
            deliveryPath: "blindPaste"
          )
        } else {
          // Consume only the remaining budget up to the fixed absolute hard deadline (Gate 2).
          let remSec = Self.remainingSeconds(until: hardDeadline)
          guard remSec > 0.005 else {
            self.finishDeliveryVerification(
              deliveryID: deliveryID,
              pasteGeneration: pasteGeneration,
              verified: false,
              text: text,
              deliveryPath: "verify_deadline_timeout"
            )
            return
          }
          focus.verifyInsertionAsync(
            expected: target.expectedValue, previous: target.previousValue, inserted: text,
            timeout: min(0.08, remSec)
          ) { [weak self] verified in
            guard let self, self.activeDeliveryID == deliveryID,
              deliveryID > self.revokedUpToDeliveryID, self.phase == .delivering
            else {
              return
            }
            self.finishDeliveryVerification(
              deliveryID: deliveryID,
              pasteGeneration: pasteGeneration,
              verified: verified,
              text: text,
              deliveryPath: "blindPaste"
            )
          }
        }
      }
    }
    deliveryTimerWork = work
    DispatchQueue.main.asyncAfter(deadline: .now() + delaySec, execute: work)
  }

  private func scheduleNativeProgressiveVerify(
    deliveryID: UInt64,
    pasteGeneration: Int,
    focus: FocusSnapshot,
    target: PreparedPasteTarget,
    text: String,
    probeOffsetsMs: [Int],
    probeIndex: Int,
    startedAt: ContinuousClock.Instant,
    deadline: ContinuousClock.Instant,
    hardDeadline: ContinuousClock.Instant
  ) {
    let isFinalProbe = (probeIndex >= probeOffsetsMs.count - 1)
    let targetInstant = startedAt.advanced(by: .milliseconds(probeOffsetsMs[probeIndex]))
    let delayDuration = ContinuousClock.now.duration(to: targetInstant)
    let delaySec = max(
      0.0,
      Double(delayDuration.components.seconds)
        + Double(delayDuration.components.attoseconds) / 1e18
    )

    deliveryTimerWork?.cancel()
    let work = DispatchWorkItem { [weak self] in
      MainActor.assumeIsolated {
        guard let self, self.activeDeliveryID == deliveryID,
          deliveryID > self.revokedUpToDeliveryID, self.phase == .delivering
        else {
          return
        }

        let remaining = ContinuousClock.now.duration(to: deadline)
        let rawRemainingSec =
          Double(remaining.components.seconds) + Double(remaining.components.attoseconds) / 1e18
        let remSec = max(0.01, rawRemainingSec)
        let isFinalStep = isFinalProbe || rawRemainingSec <= 0.0

        if !isFinalStep && target.canEarlyRestoreOnExactMatch {
          let handleOutcome: @MainActor (EarlyVerifyOutcome) -> Void = { [weak self] outcome in
            guard let self, self.activeDeliveryID == deliveryID,
              deliveryID > self.revokedUpToDeliveryID, self.phase == .delivering
            else {
              return
            }
            // Early clipboard restore is permitted ONLY on provable `.exactVerified`; any timeout,
            // busy app, or indeterminate/focus check holds clipboard until the 160 ms window ends
            // WITHOUT cancelling or extending the fixed `deliveryDeadlineWork` watchdog (Gate 2)!
            if outcome == .exactVerified {
              self.finishDeliveryVerification(
                deliveryID: deliveryID,
                pasteGeneration: pasteGeneration,
                verified: true,
                text: text,
                deliveryPath: "axVerified_early"
              )
              return
            }
            self.scheduleNativeProgressiveVerify(
              deliveryID: deliveryID,
              pasteGeneration: pasteGeneration,
              focus: focus,
              target: target,
              text: text,
              probeOffsetsMs: probeOffsetsMs,
              probeIndex: probeIndex + 1,
              startedAt: startedAt,
              deadline: deadline,
              hardDeadline: hardDeadline
            )
          }

          if let probe = self.nativeProbeOverride {
            handleOutcome(probe(target, remSec))
          } else {
            focus.probeStrictExactInsertionAsync(
              target: target,
              deadline: deadline,
              completion: handleOutcome
            )
          }
          return
        } else if !isFinalStep {
          // Same-text replacement / placeholder / contains fallback: skip early restore and jump
          // straight to the final 160 ms compatibility deadline (Gate 2).
          self.scheduleNativeProgressiveVerify(
            deliveryID: deliveryID,
            pasteGeneration: pasteGeneration,
            focus: focus,
            target: target,
            text: text,
            probeOffsetsMs: probeOffsetsMs,
            probeIndex: probeOffsetsMs.count - 1,
            startedAt: startedAt,
            deadline: deadline,
            hardDeadline: hardDeadline
          )
          return
        }

        // Final 160 ms full verification off MainActor strictly within the fixed absolute deadline (Gate 2).
        if let override = self.finalVerifyOverride {
          let verified = override(focus, target, text)
          self.finishDeliveryVerification(
            deliveryID: deliveryID,
            pasteGeneration: pasteGeneration,
            verified: verified,
            text: text,
            deliveryPath: "axVerified_full"
          )
        } else {
          let rem = ContinuousClock.now.duration(to: hardDeadline)
          let remFinalSec =
            Double(rem.components.seconds) + Double(rem.components.attoseconds) / 1e18
          guard remFinalSec > 0.005 else {
            self.finishDeliveryVerification(
              deliveryID: deliveryID,
              pasteGeneration: pasteGeneration,
              verified: false,
              text: text,
              deliveryPath: "verify_deadline_timeout"
            )
            return
          }
          focus.verifyInsertionAsync(
            expected: target.expectedValue, previous: target.previousValue, inserted: text,
            timeout: min(0.08, remFinalSec)
          ) { [weak self] verified in
            guard let self, self.activeDeliveryID == deliveryID,
              deliveryID > self.revokedUpToDeliveryID, self.phase == .delivering
            else {
              return
            }
            self.finishDeliveryVerification(
              deliveryID: deliveryID,
              pasteGeneration: pasteGeneration,
              verified: verified,
              text: text,
              deliveryPath: "axVerified_full"
            )
          }
        }
      }
    }
    deliveryTimerWork = work
    DispatchQueue.main.asyncAfter(deadline: .now() + delaySec, execute: work)
  }

  private func armDeliveryHardDeadline(
    deliveryID: UInt64,
    pasteGeneration: Int,
    text: String,
    deadline: ContinuousClock.Instant
  ) {
    cancelDeliveryDeadlineTimer()
    let fire: @MainActor () -> Void = { [weak self] in
      guard let self, self.activeDeliveryID == deliveryID,
        deliveryID > self.revokedUpToDeliveryID, self.phase == .delivering
      else {
        return
      }
      self.finishDeliveryVerification(
        deliveryID: deliveryID,
        pasteGeneration: pasteGeneration,
        verified: false,
        text: text,
        deliveryPath: "verify_deadline_timeout"
      )
    }
    let remaining = Self.remainingSeconds(until: deadline)
    if remaining <= 0.0 {
      let work = DispatchWorkItem {
        MainActor.assumeIsolated { fire() }
      }
      deliveryDeadlineWork = work
      DispatchQueue.main.async(execute: work)
      return
    }
    // Use a strict 2 ms leeway timer instead of default 10% `asyncAfter` coalescing so the
    // absolute clipboard restoration deadline fires crisply on time on Apple Silicon (Gate 2).
    let timer = DispatchSource.makeTimerSource(flags: .strict, queue: .main)
    timer.schedule(deadline: .now() + remaining, leeway: .milliseconds(2))
    timer.setEventHandler {
      MainActor.assumeIsolated { fire() }
    }
    deliveryDeadlineTimer = timer
    timer.resume()
  }

  private func finishDeliveryVerification(
    deliveryID: UInt64,
    pasteGeneration: Int,
    verified: Bool,
    text: String,
    deliveryPath: String
  ) {
    guard activeDeliveryID == deliveryID, deliveryID > revokedUpToDeliveryID else { return }
    deliveryTimerWork?.cancel()
    deliveryTimerWork = nil
    cancelDeliveryDeadlineTimer()
    // Claim single restore right BEFORE calling `clipboard.restore` while retaining
    // `activeDeliveryID == deliveryID` so any reentrant `cancel()` inside `restore()` revokes
    // publication authority without double-restoring or resurrecting discarded text (Gate 2)!
    pendingPasteGeneration = nil

    metrics.update(activeTraceID) { $0.verifyComplete = .now }
    clipboard.restore(ifOwnedBy: pasteGeneration)
    metrics.update(activeTraceID) { $0.clipboardRestored = .now }

    guard activeDeliveryID == deliveryID, deliveryID > revokedUpToDeliveryID,
      !hotkeyReducer.turnRevokedByEsc
    else {
      return
    }
    activeDeliveryID = nil

    if verified {
      _ = metrics.finishTrace(activeTraceID, deliveryPath: deliveryPath)
      complete(.cursor, triggerPrewarm: true)
    } else {
      _ = metrics.finishTrace(activeTraceID, deliveryPath: "awaitingCopy_fallback")
      enterAwaitingCopy(text, fromSuccess: true)
    }
  }

  private func abortActiveDeliveryAndRestoreClipboard() {
    if let currentID = activeDeliveryID {
      revokedUpToDeliveryID = max(revokedUpToDeliveryID, currentID)
    }
    deliveryTimerWork?.cancel()
    deliveryTimerWork = nil
    cancelDeliveryDeadlineTimer()
    activeDeliveryID = nil
    verifiedSelfRestoreBaseline = nil
    if let pasteGen = pendingPasteGeneration {
      pendingPasteGeneration = nil
      clipboard.restore(ifOwnedBy: pasteGen)
    }
  }

  /// Stops dictation and enters persistent `.awaitingCopy` (Plan B Alchemy Split) without touching
  /// the system clipboard or silently persisting anything on disk.
  func enterAwaitingCopy(_ text: String, fromSuccess: Bool = false) {
    teardown(discardAudio: true)
    discardAllDrainingSegments()
    captureDictationID.removeAll()
    batchStateUpdate {
      focus = nil
      focusInvalidated = false
      handsFree = false
      level = 0
      lastError = nil
      clipboardRoute = true
      pendingCopyText = text
      transcript = text
      phase = .awaitingCopy
    }
    if installed || panel != nil {
      showCapsule()
    }
    if fromSuccess {
      _ = metrics.finishTrace(activeTraceID, deliveryPath: "awaitingCopy")
      maybePrewarmAfterDictationSuccess()
    }
  }

  /// Explicit user click on the copy glyph: writes to clipboard first and clears transcript /
  /// shows completion checkmark ONLY if the system pasteboard write succeeds. On failure, keeps
  /// `.awaitingCopy` intact so the user can retry without losing their dictation. Never re-triggers
  /// prewarm (Gate 6).
  func confirmPendingCopy() {
    guard phase == .awaitingCopy else { return }
    let text = pendingCopyText.trimmingCharacters(in: .whitespacesAndNewlines)
    guard !text.isEmpty else {
      cancel()
      return
    }
    guard clipboard.writeDirect(text) else {
      playSound(.error)
      MurmurLog.error("manual_copy_write_failed")
      return
    }
    pendingCopyText = ""
    transcript = ""
    complete(.clipboard, triggerPrewarm: false)
  }

  /// Explicit user click on the left pod's hover ×: discards unsaved transcript without touching clipboard.
  func dismissPendingCopy() {
    guard phase == .awaitingCopy else { return }
    playSound(.cancel)
    cancel()
  }

  func complete(_ destination: DeliveryDestination, triggerPrewarm: Bool = false) {
    teardown(discardAudio: true)
    discardAllDrainingSegments()
    captureDictationID.removeAll()
    batchStateUpdate {
      lastError = nil
      pendingCopyText = ""
      transcript = ""
      clipboardRoute = (destination != .cursor)
      phase = .feedback(destination)
    }

    if destination != .cursor {
      playSound(.copied)
    }
    if triggerPrewarm {
      maybePrewarmAfterDictationSuccess()
    }

    // Plan 4B transitions directly to the crisp restrained checkmark (`✓`) for both cursor paste
    // and confirmed clipboard copy — keep hold and exit brisk and consistent.
    let holdDelay: TimeInterval = 0.42
    let fadeDuration: TimeInterval = 0.15
    panel?.dismiss(after: holdDelay, duration: fadeDuration)

    let token = generation
    DispatchQueue.main.asyncAfter(deadline: .now() + holdDelay + fadeDuration + 0.04) { [weak self] in
      guard let self, self.generation == token else { return }
      self.cancel()
    }
  }

  private func maybePrewarmAfterDictationSuccess() {
    guard activeDictationID > 0, configStore.lastError == nil, configStore.prewarmEnabled else {
      return
    }
    // Always evaluate LIVE configStore policy & credentials (never dial old/disabled credentials
    // captured at dictation start, Gate 6).
    let liveSnapshot = configStore.sessionSnapshot(for: configStore.activeProvider)
    guard liveSnapshot.prewarmEnabled, !liveSnapshot.apiKey.isEmpty else { return }
    _ = prewarmer.warmOnceAfterSuccess(dictationID: activeDictationID, snapshot: liveSnapshot)
  }

  /// Normal empty-speech ending (no words recognized despite clean connection):
  /// calmly settles to a neutral frosted-silver dash and fades out — never raises an error,
  /// never plays an error tone, and never pollutes menu bar status or error logs.
  func finishEmpty() {
    teardown(discardAudio: true)
    discardAllDrainingSegments()
    captureDictationID.removeAll()
    batchStateUpdate {
      clipboardRoute = false
      phase = .empty
    }

    let holdDelay: TimeInterval = 0.34
    let fadeDuration: TimeInterval = 0.16
    panel?.dismiss(after: holdDelay, duration: fadeDuration)

    let token = generation
    DispatchQueue.main.asyncAfter(deadline: .now() + holdDelay + fadeDuration + 0.04) { [weak self] in
      guard let self, self.generation == token else { return }
      self.cancel()
    }
  }

  func handleSessionFailure(_ reason: String, logCode: String = "session_error") {
    let myCancelEpoch = cancelEpoch
    let myBeginEpoch = beginEpoch
    let myAbortEpoch = hotkeyReducer.abortEpoch
    if phase != .delivering, activeDeliveryID != nil {
      abortActiveDeliveryAndRestoreClipboard()
      guard cancelEpoch == myCancelEpoch, beginEpoch == myBeginEpoch,
        hotkeyReducer.abortEpoch == myAbortEpoch
      else { return }
    }
    let partial = transcript.trimmingCharacters(in: .whitespacesAndNewlines)
    if !partial.isEmpty {
      // Hold partial speech in the persistent Alchemy Split HUD without silently overwriting
      // the clipboard or triggering prewarm; log ONLY allowlisted code (never raw server text!).
      MurmurLog.error("session_interrupted code=\(logCode) partial=true")
      enterAwaitingCopy(partial, fromSuccess: false)
      return
    }
    showNotice(.error(reason), logCode: logCode)
  }

  func showNotice(_ signal: NoticeSignal, logCode: String? = nil) {
    let myCancelEpoch = cancelEpoch
    let myBeginEpoch = beginEpoch
    if activeDeliveryID != nil {
      abortActiveDeliveryAndRestoreClipboard()
      guard cancelEpoch == myCancelEpoch, beginEpoch == myBeginEpoch else { return }
    }
    teardown(discardAudio: true)
    discardAllDrainingSegments()
    captureDictationID.removeAll()
    hotkeyReducer.invalidateQueuedEffects()
    MurmurLog.error("notice code=\(logCode ?? signal.safeLogCode)")
    batchStateUpdate {
      lastError = signal.statusText
      phase = .notice(signal)
    }
    syncReducerPhase(force: true)
    playSound(signal.isSetupRequired ? .cancel : .error)

    let token = generation
    let holdDelay: TimeInterval = 1.15
    let fadeDuration: TimeInterval = 0.18
    let scheduleNoticeExit: @MainActor () -> Void = { [weak self] in
      guard let self, self.generation == token else { return }
      self.showCapsule()
      self.panel?.dismiss(after: holdDelay, duration: fadeDuration)
      DispatchQueue.main.asyncAfter(deadline: .now() + holdDelay + fadeDuration + 0.05) {
        [weak self] in
        guard let self, self.generation == token else { return }
        self.cancel()
      }
    }

    if pressedAt != nil {
      DispatchQueue.main.asyncAfter(deadline: .now() + 0.095) {
        MainActor.assumeIsolated {
          scheduleNoticeExit()
        }
      }
    } else {
      scheduleNoticeExit()
    }
  }

  // MARK: - Teardown & Presentation
  func shutdown() {
    cancelEpoch &+= 1
    abortActiveDeliveryAndRestoreClipboard()
    prewarmer.shutdown()
    focusMonitor.detach()
    configStore.stopWatching()
    hotkey.invalidate()
    maintenanceTimer?.invalidate()
    maintenanceTimer = nil
    maintenanceInterval = nil
    for observer in observers {
      NotificationCenter.default.removeObserver(observer)
      NSWorkspace.shared.notificationCenter.removeObserver(observer)
    }
    observers.removeAll()
    installed = false
    cancel()
  }

  /// Closes active capture & live session and increments `generation` ONLY (never touches
  /// `activeDeliveryID` or `pendingPasteGeneration`, Gate 2!).
  func teardown(discardAudio: Bool = true) {
    generation += 1
    activeFinalizingSealID = 0
    deferredHardDeadline = nil
    verifiedSelfRestoreBaseline = nil
    settleWorkItem?.cancel()
    settleWorkItem = nil
    observationDeadlineWorkItem?.cancel()
    observationDeadlineWorkItem = nil
    cancelEOSSendTimeout()
    prewarmer.invalidateRotationCandidate()
    session?.onEvent = { _ in }
    session?.onEndSent = {}
    session?.close()
    session = nil
    pendingControlQueueOpsOnCurrentRouter = 0
    audioRouter.switchSink(to: nil, sessionID: 0)
    if let activeCapture = capture {
      capture = nil
      if discardAudio {
        activeCapture.cancelAndStopAsync()
      } else {
        activeCapture.sealAndStopAsync()
      }
    }
  }

  func cancel() {
    cancelEpoch &+= 1
    abortActiveDeliveryAndRestoreClipboard()
    teardown(discardAudio: true)
    discardAllDrainingSegments()
    captureDictationID.removeAll()
    pendingResumeCount = 0
    hotkeyReducer.clearEscRevocation()
    panel?.hideImmediately()
    batchStateUpdate {
      focus = nil
      focusInvalidated = false
      prefix = ""
      currentSessionText = ""
      transcript = ""
      pendingCopyText = ""
      currentClientReceivedTranscript = false
      retriedCurrentSession = false
      clipboardBaselineUnavailable = false
      hasFrozenTapBaseline = false
      level = 0
      handsFree = false
      clipboardRoute = false
      phase = .idle
    }
    syncReducerPhase(force: true)
  }

  func showCapsule() {
    let hud = panel ?? makeCapsulePanel()
    hud.sync(with: self)
    hud.present()
  }

  func resetCapsulePosition() {
    defaults.removeObject(forKey: "hudX")
    defaults.removeObject(forKey: "hudY")
    panel?.recenter()
  }

  private func makeCapsulePanel() -> CapsulePanel {
    let hud = CapsulePanel(defaults: defaults)
    hud.onClickNotice = { [weak self] in
      guard let self, case .notice(let signal) = self.phase else { return }
      self.cancel()
      self.onNoticeAction?(signal)
    }
    hud.onConfirmPendingCopy = { [weak self] in
      self?.confirmPendingCopy()
    }
    hud.onDismissPendingCopy = { [weak self] in
      self?.dismissPendingCopy()
    }
    panel = hud
    return hud
  }
}
