import AVFoundation
import AppKit

@MainActor
final class DictationEngine {
  // MARK: - Configuration & System Services
  let configStore: ConfigStore
  let defaults: UserDefaults
  let clipboard: ClipboardVault
  let hotkey = HotkeyMonitor()

  var onStateChange: (() -> Void)?
  var onNoticeAction: ((NoticeSignal) -> Void)?

  // MARK: - Live Session State
  var phase: DictationPhase = .idle { didSet { if oldValue != phase { notifyState() } } }
  var handsFree: Bool = false { didSet { if oldValue != handsFree { notifyState() } } }
  var clipboardRoute: Bool = false { didSet { if oldValue != clipboardRoute { notifyState() } } }
  var level: Double = 0

  /// Accumulated verbatim transcript kept purely in memory (never displayed in the floating HUD
  /// and never persisted to disk).
  var transcript: String = ""
  /// Transient transcript held strictly while `.awaitingCopy` is on screen; cleared on copy/cancel/Fn.
  var pendingCopyText: String = ""
  var lastError: String? { didSet { if oldValue != lastError { notifyState() } } }

  // MARK: - System Readiness
  var micAuthorized: Bool = false
  var accessibilityTrusted: Bool = false
  var globeSetting: GlobeKeySetting = .doNothing
  var fnPhysicallyDown: Bool = false

  // MARK: - Runtime Internals
  var session: (any LiveTranscriber)?
  var capture: AudioCapture?
  var panel: CapsulePanel?
  var focus: FocusSnapshot? {
    didSet {
      focusWatch = focus?.watchChanges { [weak self] in
        guard let self, self.phase.isActiveSession else { return }
        self.focus = nil
        self.clipboardRoute = true
      }
    }
  }

  private var focusWatch: FocusWatch?
  var generation = 0
  var prefix = ""
  var closingCount = 0
  var pressedAt: TimeInterval?
  var stopOnRelease = false
  private var resumedClosingCount: Int?
  var expires = Date()
  var sessionStartedAt = Date.distantPast
  var lastVoice = Date.distantPast
  var lastConfirmation = Date.distantPast
  private var lastSystemStateRefresh = Date.distantPast
  private var maintenanceTimer: Timer?
  private var settleWorkItem: DispatchWorkItem?

  /// Long hands-free Gemini Live sessions rotate to a fresh zero-history WebSocket at natural
  /// silence boundaries so server-side session context never grows unbounded.
  static let geminiHandsFreeRotationInterval: TimeInterval = 55.0
  static let geminiRotationSilenceWindow: TimeInterval = 1.6
  private var observers: [NSObjectProtocol] = []
  private var installed = false
  private var lastSyncedLaunchAtLogin: Bool?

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
    clipboard: ClipboardVault = ClipboardVault()
  ) {
    self.configStore = configStore
    self.defaults = defaults
    self.clipboard = clipboard

    // Ensure no legacy silent transcript cache remains persisted in UserDefaults.
    defaults.removeObject(forKey: "lastTranscript")

    configStore.onReload = { [weak self] in
      guard let self else { return }
      if self.configStore.lastError == nil {
        self.lastError = nil
        self.syncLaunchAtLoginIfNeeded()
      }
      self.notifyState()
    }

    refreshSystemState()
  }

  private func notifyState() {
    panel?.sync(with: self)
    onStateChange?()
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

    hotkey.onEvent = { [weak self] event in
      guard let self else { return false }
      let consumes =
        event.type == .keyDown && event.keyCode == HotkeyMonitor.escKeyCode
        && self.phase.isCancellableWithEsc
      self.handleKeyEvent(event)
      return consumes
    }
    hotkey.onInterruption = { [weak self] in self?.hotkeyInterrupted() }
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

    let timer = Timer(timeInterval: 0.25, repeats: true) { [weak self] _ in
      Task { @MainActor in
        guard let self else { return }
        self.checkFocus()
        self.finishIfExpired()
        self.rotateGeminiSessionIfNeeded()
        let needsPoll =
          !self.hotkey.isInstalled || !self.accessibilityTrusted || !self.micAuthorized
          || !self.globeSetting.isClean
        if needsPoll && Date().timeIntervalSince(self.lastSystemStateRefresh) >= 2.0 {
          self.refreshSystemState()
        }
      }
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
    if installed && ax && !hotkey.isInstalled { hotkey.installIfTrusted() }
    let globe = GlobeKeySetting.current()
    if globe != globeSetting {
      globeSetting = globe
      changed = true
    }
    if changed { notifyState() }
  }

  func finishIfExpired(now: Date = Date()) {
    if phase == .listening && handsFree && now >= expires { finish() }
  }

  /// Rotates a long-running hands-free Gemini Live WebSocket during a natural silence gap so
  /// server-side context stays bounded while preserving confirmed text locally in `prefix`.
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

    let resolvedKey = configStore.apiKey(for: .gemini)
    guard makeClient != nil || !resolvedKey.isEmpty else { return false }

    current.close()
    prefix = transcript
    let fresh =
      makeClient?()
      ?? TranscriberFactory.make(
        provider: .gemini,
        model: configStore.model(for: .gemini),
        endpoint: configStore.endpoint(for: .gemini)
      )
    attach(fresh)
    sessionStartedAt = now
    if makeClient == nil {
      Task { @MainActor [weak self, weak fresh] in
        guard let self, let fresh, self.session === fresh else { return }
        await fresh.run(key: resolvedKey)
      }
    }
    return true
  }

  func audioConfigurationChanged(_ engine: AVAudioEngine) {
    if let capture, capture.engine === engine, phase == .listening,
      !capture.routeIsIntact(devices: AudioDeviceManager.inputDevices())
    {
      handleSessionFailure("麦克风连接已改变")
    }
  }

  // MARK: - Hotkey Handling (Strictly Fn + Esc)
  func hotkeyInterrupted() {
    fnPhysicallyDown = false
    invalidatePress(interrupted: true)
  }

  private func invalidatePress(interrupted: Bool) {
    guard pressedAt != nil else { return }
    pressedAt = nil
    if let count = resumedClosingCount {
      finish()
      closingCount = count
    } else if !stopOnRelease {
      if interrupted && phase == .listening { finish() } else { cancel() }
    }
    resumedClosingCount = nil
    stopOnRelease = false
  }

  func handleKeyEvent(_ event: NSEvent) {
    if event.type == .systemDefined && event.subtype.rawValue != 8 { return }

    if event.type == .keyDown && event.keyCode == HotkeyMonitor.escKeyCode
      && phase.isCancellableWithEsc
    {
      SoundEffects.shared.play(.cancel, enabled: soundEnabled)
      cancel()
      return
    }

    guard event.type == .flagsChanged && event.keyCode == HotkeyMonitor.fnKeyCode else {
      guard pressedAt != nil else { return }
      invalidatePress(interrupted: false)
      return
    }

    let fnDown = event.modifierFlags.contains(.function)
    guard fnDown != fnPhysicallyDown else { return }
    fnPhysicallyDown = fnDown
    let unmodified = event.modifierFlags.intersection([.command, .control, .shift, .option]).isEmpty
    if fnDown && !unmodified { return }

    if fnDown {
      guard phase != .delivering, pressedAt == nil else { return }
      if case .notice = phase { cancel() }
      if case .feedback = phase { cancel() }
      if phase == .empty { cancel() }
      if phase == .awaitingCopy { cancel() }
      pressedAt = event.timestamp
      resumedClosingCount = phase == .finalizing ? closingCount : nil
      stopOnRelease = (phase == .listening && handsFree)
      if !stopOnRelease {
        begin(resume: phase == .finalizing)
      }
    } else if let start = pressedAt {
      pressedAt = nil
      resumedClosingCount = nil
      guard phase == .listening else { return }
      if stopOnRelease || event.timestamp > start + 0.30 {
        finish()
      } else {
        handsFree = true
        SoundEffects.shared.play(.lockHandsFree, enabled: soundEnabled)
      }
    }
  }

  // MARK: - Session Lifecycle (Route 1: Pure WebSocket Streaming, Zero Live Text UI)
  func prepareTranscript(resume: Bool) -> (any LiveTranscriber)? {
    // OpenAI Realtime `intent=transcription` sessions are stateless per commit so resuming the
    // warm socket stays clean. Gemini Live accumulates turn history inside a WebSocket session,
    // so resuming during `.finalizing` always tears down the previous socket and starts a fresh
    // zero-history WebSocket while preserving already-confirmed text locally in `prefix`.
    if resume, phase == .finalizing, let live = session, live.provider != .gemini {
      generation += 1
      settleWorkItem?.cancel()
      settleWorkItem = nil
      live.resumeAudio()
      return live
    }
    teardown()
    pendingCopyText = ""
    prefix = resume ? transcript : ""
    transcript = prefix
    lastVoice = .distantPast
    lastConfirmation = .distantPast
    expires = Date().addingTimeInterval(300)
    return nil
  }

  func begin(resume: Bool = false) {
    guard phase != .delivering else { return }
    let live = prepareTranscript(resume: resume)

    if live == nil {
      configStore.reloadIfChanged(notify: true)
      if let cfgError = configStore.lastError {
        showNotice(.configError(cfgError))
        return
      }
    }

    let chosenProvider = live?.provider ?? configStore.activeProvider
    let resolvedKey = configStore.apiKey(for: chosenProvider)

    guard live != nil || !resolvedKey.isEmpty else {
      showNotice(.missingKey(chosenProvider))
      return
    }
    guard AVCaptureDevice.authorizationStatus(for: .audio) == .authorized else {
      micAuthorized = false
      showNotice(.missingMic)
      return
    }

    if !resume { focus = FocusSnapshot.current() }
    clipboardRoute = (focus == nil)
    phase = .listening
    handsFree = false
    lastError = nil

    let client =
      live
      ?? TranscriberFactory.make(
        provider: chosenProvider,
        model: configStore.model(for: chosenProvider),
        endpoint: configStore.endpoint(for: chosenProvider)
      )
    if live == nil {
      attach(client)
      sessionStartedAt = Date()
    }

    let audio = AudioCapture()
    capture = audio

    do {
      try audio.start(sampleRate: client.sampleRate, deviceQuery: configStore.inputDeviceQuery) {
        [weak self, weak audio] data, rms in
        let voiceAt = rms > 0.012 ? Date() : nil
        DispatchQueue.main.async {
          guard let self, let audio, self.capture === audio,
            let active = self.session, !active.ending, !active.closed
          else { return }
          if let voiceAt { self.lastVoice = voiceAt }
          active.appendAudio(data)
          if self.phase == .listening {
            let scaled = min(1.0, rms * 10.5)
            self.level = self.level * 0.30 + scaled * 0.70
            self.panel?.updateAudioLevel(self.level)
          }
        }
      }

      if live == nil {
        Task { @MainActor [weak self, weak client] in
          guard let self, let client, self.session === client else { return }
          await client.run(key: resolvedKey)
        }
      }

      // Delay HUD appearance by 95ms so fast Fn+Arrow / Fn+Delete combos never flash.
      let token = generation
      DispatchQueue.main.asyncAfter(deadline: .now() + 0.095) { [weak self] in
        guard let self, self.generation == token, self.phase == .listening else { return }
        if !self.handsFree { SoundEffects.shared.play(.start, enabled: self.soundEnabled) }
        self.showCapsule()
      }
    } catch {
      handleSessionFailure(error.localizedDescription)
    }
  }

  func attach(_ client: any LiveTranscriber) {
    session = client

    client.onEndSent = { [weak self, weak client] in
      guard let self, let client, self.session === client, self.phase == .finalizing else { return }
      let token = self.generation
      if self.tailConfirmed {
        self.scheduleSettleDelivery(for: client, delay: 0.18)
      }
      // Natural convergence cap: 1.5s after end-of-stream marker.
      DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) { [weak self, weak client] in
        guard let self, let client, self.session === client, self.generation == token,
          self.phase == .finalizing
        else { return }
        self.concludeObservation()
      }
    }

    client.onEvent = { [weak self, weak client] event in
      guard let self, let client, self.session === client else { return }
      switch event {
      case .ready:
        break
      case .transcript(let text):
        self.lastConfirmation = Date()
        self.transcript = self.prefix + text
        if self.phase == .finalizing && client.endSent && !self.transcript.isEmpty {
          self.scheduleSettleDelivery(for: client, delay: 0.22)
        }
      case .completed:
        if self.phase == .finalizing && client.endSent {
          self.deliver()
        }
      case .error(let reason):
        self.handleSessionFailure(reason)
      }
    }
  }

  private var tailConfirmed: Bool {
    !transcript.isEmpty && lastConfirmation >= lastVoice
  }

  func concludeObservation() {
    guard phase == .finalizing else { return }
    let trimmed = transcript.trimmingCharacters(in: .whitespacesAndNewlines)
    if !trimmed.isEmpty {
      deliver()
    } else if lastVoice == .distantPast {
      cancel()
    } else {
      finishEmpty()
    }
  }

  private func scheduleSettleDelivery(for client: any LiveTranscriber, delay: TimeInterval) {
    settleWorkItem?.cancel()
    let work = DispatchWorkItem { [weak self, weak client] in
      guard let self, let client, self.session === client, self.phase == .finalizing else { return }
      if !self.transcript.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
        self.deliver()
      }
    }
    settleWorkItem = work
    DispatchQueue.main.asyncAfter(deadline: .now() + delay, execute: work)
  }

  func applicationActivated(_ pid: pid_t) {
    guard phase.isActiveSession, let focus, pid != focus.app else { return }
    if pid == ProcessInfo.processInfo.processIdentifier { return }
    self.focus = nil
    clipboardRoute = true
  }

  func checkFocus() {
    guard phase.isActiveSession, let focus else { return }
    if !focus.matches() {
      if NSWorkspace.shared.frontmostApplication?.processIdentifier
        == ProcessInfo.processInfo.processIdentifier
      {
        return
      }
      self.focus = nil
      clipboardRoute = true
    }
  }

  func finish() {
    guard phase == .listening else { return }
    phase = .finalizing
    SoundEffects.shared.play(.stop, enabled: soundEnabled)
    closingCount = clipboard.board.changeCount
    capture?.stop()
    capture = nil
    level = 0
    panel?.updateAudioLevel(0)

    let token = generation
    if let client = session {
      DispatchQueue.main.async { [weak self, weak client] in
        guard let self, let client, self.generation == token, self.session === client,
          self.phase == .finalizing
        else { return }
        client.finish()
      }
    }

    DispatchQueue.main.asyncAfter(deadline: .now() + 12) { [weak self] in
      guard let self, self.generation == token, self.phase == .finalizing,
        self.session?.endSent != true
      else { return }
      self.handleSessionFailure("连接超时")
    }
  }

  // MARK: - Delivery (Zero-Friction Paste or Persistent Alchemy Split Manual Copy)
  func deliver() {
    let text = transcript.trimmingCharacters(in: .whitespacesAndNewlines)
    guard !text.isEmpty else {
      if lastVoice == .distantPast {
        cancel()
      } else {
        finishEmpty()
      }
      return
    }
    transcript = text

    checkFocus()

    // When there is no active editable focus, focus shifted away, or the user manually copied newer
    // content during finalizing, never overwrite the clipboard — hold persistently in `.awaitingCopy`
    // until the user explicitly clicks Copy (or cancels via Esc / left pod × / next Fn).
    guard let focus, closingCount == clipboard.board.changeCount else {
      enterAwaitingCopy(text)
      return
    }

    let previousValue = focus.currentAXValue()
    let expected = focus.expectedValue(afterInserting: text)
    guard focus.strategy == .blindPaste || expected != nil, focus.matches() else {
      enterAwaitingCopy(text)
      return
    }

    guard let pasteGeneration = clipboard.write(text, ifUnchangedSince: closingCount) else {
      enterAwaitingCopy(text)
      return
    }

    guard clipboard.board.changeCount == pasteGeneration, focus.paste() else {
      clipboard.restore(ifOwnedBy: pasteGeneration)
      enterAwaitingCopy(text)
      return
    }

    teardown()
    let token = generation
    phase = .delivering

    let restoreDelay: TimeInterval = focus.strategy == .axVerified ? 0.16 : 0.20
    DispatchQueue.main.asyncAfter(deadline: .now() + restoreDelay) { [weak self] in
      guard let self, self.generation == token, self.phase == .delivering else { return }
      if focus.verifyInsertion(expected: expected, previous: previousValue, inserted: text) {
        self.clipboard.restore(ifOwnedBy: pasteGeneration)
        self.complete(.cursor)
      } else {
        self.clipboard.restore(ifOwnedBy: pasteGeneration)
        self.enterAwaitingCopy(text)
      }
    }
  }

  /// Stops dictation and enters persistent `.awaitingCopy` (Plan B Alchemy Split) without touching
  /// the system clipboard or silently persisting anything on disk.
  func enterAwaitingCopy(_ text: String) {
    teardown()
    focus = nil
    handsFree = false
    level = 0
    lastError = nil
    clipboardRoute = true
    pendingCopyText = text
    transcript = text
    phase = .awaitingCopy
    if installed || panel != nil {
      showCapsule()
    }
  }

  /// Explicit user click on the warm sand-gold Copy pebble: writes to clipboard now, plays reverse
  /// Gooey merge + platinum ✓, then dismisses the HUD cleanly.
  func confirmPendingCopy() {
    guard phase == .awaitingCopy else { return }
    let text = pendingCopyText.trimmingCharacters(in: .whitespacesAndNewlines)
    guard !text.isEmpty else {
      cancel()
      return
    }
    pendingCopyText = ""
    transcript = ""
    clipboard.writeDirect(text)
    complete(.clipboard)
  }

  /// Explicit user click on the left pod's hover ×: discards unsaved transcript without touching clipboard.
  func dismissPendingCopy() {
    guard phase == .awaitingCopy else { return }
    SoundEffects.shared.play(.cancel, enabled: soundEnabled)
    cancel()
  }

  func complete(_ destination: DeliveryDestination) {
    lastError = nil
    teardown()
    pendingCopyText = ""
    transcript = ""
    clipboardRoute = (destination != .cursor)
    phase = .feedback(destination)

    if destination != .cursor {
      SoundEffects.shared.play(.copied, enabled: soundEnabled)
    }

    // Cursor paste plays quick A1 ✓ (0.42s); manual copy plays reverse ease-in-out Gooey merge
    // (0.34s) + A1 ✓ (0.44s) before fading out.
    let holdDelay: TimeInterval = destination == .cursor ? 0.42 : 0.78
    let fadeDuration: TimeInterval = destination == .cursor ? 0.14 : 0.16
    panel?.dismiss(after: holdDelay, duration: fadeDuration)

    let token = generation
    DispatchQueue.main.asyncAfter(deadline: .now() + holdDelay + fadeDuration + 0.04) { [weak self] in
      guard let self, self.generation == token else { return }
      self.cancel()
    }
  }

  /// Normal empty-speech ending (no words recognized despite clean connection):
  /// calmly settles to a neutral frosted-silver dash and fades out — never raises an error,
  /// never plays an error tone, and never pollutes menu bar status or error logs.
  func finishEmpty() {
    teardown()
    clipboardRoute = false
    phase = .empty

    let holdDelay: TimeInterval = 0.34
    let fadeDuration: TimeInterval = 0.16
    panel?.dismiss(after: holdDelay, duration: fadeDuration)

    let token = generation
    DispatchQueue.main.asyncAfter(deadline: .now() + holdDelay + fadeDuration + 0.04) { [weak self] in
      guard let self, self.generation == token else { return }
      self.cancel()
    }
  }

  func handleSessionFailure(_ reason: String) {
    let partial = transcript.trimmingCharacters(in: .whitespacesAndNewlines)
    if !partial.isEmpty {
      // Hold partial speech in the persistent Alchemy Split HUD without silently overwriting
      // the clipboard or persisting anything to disk.
      MurmurLog.error("Session interrupted (\(reason)); holding partial transcript for manual copy")
      enterAwaitingCopy(partial)
      return
    }
    showNotice(.error(reason))
  }

  func showNotice(_ signal: NoticeSignal) {
    teardown()
    lastError = signal.statusText
    MurmurLog.error(signal.statusText)
    phase = .notice(signal)
    SoundEffects.shared.play(signal.isSetupRequired ? .cancel : .error, enabled: soundEnabled)

    let token = generation
    if pressedAt != nil {
      DispatchQueue.main.asyncAfter(deadline: .now() + 0.095) { [weak self] in
        guard let self, self.generation == token else { return }
        self.showCapsule()
      }
    } else {
      showCapsule()
    }

    let holdDelay: TimeInterval = 1.15
    let fadeDuration: TimeInterval = 0.18
    panel?.dismiss(after: holdDelay, duration: fadeDuration)
    DispatchQueue.main.asyncAfter(deadline: .now() + holdDelay + fadeDuration + 0.05) { [weak self] in
      guard let self, self.generation == token else { return }
      self.cancel()
    }
  }

  // MARK: - Teardown & Presentation
  func shutdown() {
    configStore.stopWatching()
    hotkey.invalidate()
    maintenanceTimer?.invalidate()
    maintenanceTimer = nil
    for observer in observers {
      NotificationCenter.default.removeObserver(observer)
      NSWorkspace.shared.notificationCenter.removeObserver(observer)
    }
    observers.removeAll()
    installed = false
    cancel()
  }

  func teardown() {
    generation += 1
    settleWorkItem?.cancel()
    settleWorkItem = nil
    session?.close()
    session = nil
    capture?.stop()
    capture = nil
  }

  func cancel() {
    teardown()
    pressedAt = nil
    resumedClosingCount = nil
    stopOnRelease = false
    focus = nil
    panel?.hideImmediately()
    phase = .idle
    handsFree = false
    clipboardRoute = false
    pendingCopyText = ""
    transcript = ""
    prefix = ""
    level = 0
  }

  func showCapsule() {
    if panel == nil {
      let hud = CapsulePanel()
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
    }
    panel?.sync(with: self)
    panel?.present()
  }

  func resetCapsulePosition() {
    defaults.removeObject(forKey: "hudX")
    defaults.removeObject(forKey: "hudY")
    panel?.recenter()
  }
}
