import AVFoundation
import AppKit
import Combine
import SwiftUI

enum VoiceOverAnnouncer {
  @MainActor
  static func announce(_ message: String) {
    guard !message.isEmpty, NSWorkspace.shared.isVoiceOverEnabled else { return }
    NSAccessibility.post(
      element: NSApp as Any,
      notification: .announcementRequested,
      userInfo: [
        .announcement: message,
        .priority: NSAccessibilityPriorityLevel.high.rawValue,
      ]
    )
  }
}

@MainActor
final class Coordinator: ObservableObject {
  // MARK: - User Preferences
  @Published var mode: TranscriptionMode {
    didSet { defaults.set(mode.rawValue, forKey: "transcriptionMode") }
  }
  @Published var soundEnabled: Bool {
    didSet { defaults.set(soundEnabled, forKey: "soundEnabled") }
  }
  @Published var selectedMicUID: String {
    didSet {
      defaults.set(selectedMicUID, forKey: "selectedMicUID")
      if micMonitoring { restartMicMonitor() }
    }
  }

  // MARK: - Live Session State
  @Published var phase: DictationPhase = .idle
  @Published var final: String = ""
  @Published var interim: String = ""
  @Published var message: String = ""
  @Published var level: Double = 0
  @Published var bands: [Double] = Array(repeating: 0, count: 7)
  @Published var clipboardRoute: Bool = false
  @Published var handsFree: Bool = false
  @Published var drafts: [Draft] = []
  @Published var holdingOverflow: Draft?

  // MARK: - Hardware / System Readiness & Interactive States
  @Published var hasAPIKey: Bool = false
  var keyStatusLoaded = false
  @Published var inputDevices: [AudioInputDevice] = []
  @Published var micAuthorized: Bool = false
  @Published var accessibilityTrusted: Bool = false
  @Published var globeSetting: GlobeKeySetting = .doNothing
  @Published var fnPhysicallyDown: Bool = false
  @Published var fnTestGesture: String = ""
  @Published var monitorBands: [Double] = Array(repeating: 0, count: 7)
  @Published var previewActive: Bool = false

  var settingsFnTestActive: Bool = false {
    didSet {
      if !settingsFnTestActive {
        testPressStarted = nil
        fnTestGesture = ""
      }
    }
  }
  private var testPressStarted: TimeInterval?
  var settingsWindowIsKey: () -> Bool = { false }
  private var resumedClosingCount: Int?
  var session: GeminiClient?
  let clipboard: ClipboardVault
  let defaults: UserDefaults
  var capture: AudioCapture?
  private var micMonitor: AudioCapture?
  private var micMonitoring = false
  private var monitorRequested = false
  var focus: FocusSnapshot? {
    didSet {
      focusWatch = focus?.watchChanges { [weak self] in
        guard let self, self.phase.isActiveSession || self.phase == .review else { return }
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
  var lockedDuringPress = false
  var panel: CapsulePanel?
  private var maintenanceTimer: Timer?
  private var settleWorkItem: DispatchWorkItem?
  private var previewTask: Task<Void, Never>?
  let hotkey = HotkeyMonitor()
  private var installed = false
  private var observers: [NSObjectProtocol] = []
  var expires = Date()
  var reviewID: UUID?
  var lastVoice = Date.distantPast
  var lastConfirmation = Date.distantPast
  private var lastSystemStateRefresh = Date.distantPast
  private var recordingMode: TranscriptionMode?

  private struct DraftArchive: Codable {
    var drafts: [Draft]
    var pending: Draft?

    // A damaged entry must not hide its healthy neighbors.
    struct Entry: Decodable {
      let draft: Draft?
      init(from decoder: Decoder) { draft = try? Draft(from: decoder) }
    }

    init(drafts: [Draft], pending: Draft?) {
      self.drafts = drafts
      self.pending = pending
    }

    init(from decoder: Decoder) throws {
      let container = try decoder.container(keyedBy: CodingKeys.self)
      drafts = try container.decode([Entry].self, forKey: .drafts).compactMap(\.draft)
      pending = try? container.decode(Draft.self, forKey: .pending)
    }
  }

  var menuBarSymbol: String {
    switch phase {
    case .listening:
      return handsFree ? "waveform.circle.fill" : "waveform.badge.mic"
    case .finalizing, .delivering:
      return "waveform"
    case .review:
      return "waveform.badge.exclamationmark"
    default:
      return drafts.contains(where: \.isReview) ? "waveform.badge.exclamationmark" : "waveform"
    }
  }

  var needsSetup: Bool {
    !hasAPIKey || !micAuthorized || !accessibilityTrusted
  }

  init(defaults: UserDefaults = .standard, clipboard: ClipboardVault = ClipboardVault()) {
    self.defaults = defaults
    self.clipboard = clipboard

    if let rawMode = defaults.string(forKey: "transcriptionMode"),
      let parsed = TranscriptionMode(rawValue: rawMode)
    {
      self.mode = parsed
    } else if defaults.bool(forKey: "smart") {
      self.mode = .smart
    } else {
      self.mode = .verbatim
    }

    if defaults.object(forKey: "soundEnabled") == nil {
      self.soundEnabled = true
    } else {
      self.soundEnabled = defaults.bool(forKey: "soundEnabled")
    }

    self.selectedMicUID = defaults.string(forKey: "selectedMicUID") ?? ""

    if let data = defaults.data(forKey: "drafts") {
      let decoder = JSONDecoder()
      if let archive = try? decoder.decode(DraftArchive.self, from: data) {
        drafts = archive.drafts
        holdingOverflow = archive.pending
      } else if let previous = try? decoder.decode([DraftArchive.Entry].self, from: data) {
        drafts = previous.compactMap(\.draft)
        persist()
      }
    }
    prune()
    if trimDeliveredSlots() { persist() }
    refreshSystemState()
  }

  func install() {
    guard !installed else { return }
    installed = true

    hotkey.onEvent = { [weak self] event in
      guard let self else { return false }
      let consumes =
        event.type == .keyDown && event.keyCode == HotkeyMonitor.escKeyCode
        && self.phase.isActiveSession
      self.handleKeyEvent(event)
      return consumes
    }
    hotkey.installIfTrusted()

    hotkey.onInterruption = { [weak self] in self?.hotkeyInterrupted() }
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
        self.prune()
        let needsPoll =
          !self.hotkey.isInstalled || !self.accessibilityTrusted || !self.micAuthorized
          || !self.globeSetting.isClean || self.settingsWindowIsKey()
        if needsPoll && Date().timeIntervalSince(self.lastSystemStateRefresh) >= 2.0 {
          self.refreshSystemState()
        }
      }
    }
    maintenanceTimer = timer
    RunLoop.main.add(timer, forMode: .common)
  }

  func finishIfExpired(now: Date = Date()) {
    if phase == .listening && handsFree && !previewActive && now >= expires { finish() }
  }

  func refreshSystemState() {
    lastSystemStateRefresh = Date()
    let mic = AVCaptureDevice.authorizationStatus(for: .audio) == .authorized
    if mic != micAuthorized { micAuthorized = mic }
    let ax = AXIsProcessTrusted()
    if ax != accessibilityTrusted { accessibilityTrusted = ax }
    if ax && !hotkey.isInstalled { hotkey.installIfTrusted() }
    let globe = GlobeKeySetting.current()
    if globe != globeSetting { globeSetting = globe }
    if inputDevices.isEmpty { refreshAudioDevices() }
  }

  func refreshAudioDevices() {
    let devices = AudioDeviceManager.inputDevices()
    if devices != inputDevices { inputDevices = devices }
  }

  func audioConfigurationChanged(_ engine: AVAudioEngine) {
    refreshAudioDevices()
    if let capture, capture.engine === engine, phase == .listening,
      !capture.routeIsIntact(devices: inputDevices)
    {
      enterReview("麦克风连接已改变")
    } else if let monitor = micMonitor, monitor.engine === engine, micMonitoring,
      !monitor.routeIsIntact(devices: inputDevices)
    {
      restartMicMonitor()
    }
  }

  // MARK: - Settings Live Mic Monitor
  func startMicMonitor() {
    monitorRequested = true
    guard !micMonitoring, micAuthorized, phase == .idle else { return }
    micMonitoring = true
    let monitor = AudioCapture()
    micMonitor = monitor
    let uid = selectedMicUID.isEmpty ? nil : selectedMicUID
    do {
      try monitor.start(deviceUID: uid, emitPCM: false) {
        [weak self, weak monitor] _, _, newBands in
        DispatchQueue.main.async {
          guard let self, let monitor, self.micMonitor === monitor, self.phase == .idle else {
            return
          }
          self.monitorBands = zip(self.monitorBands, newBands).map { old, new in
            old * 0.45 + new * 0.55
          }
        }
      }
    } catch {
      micMonitoring = false
      micMonitor = nil
    }
  }

  func stopMicMonitor() {
    monitorRequested = false
    suspendMicMonitor()
  }

  private func suspendMicMonitor() {
    micMonitoring = false
    micMonitor?.stop()
    micMonitor = nil
    monitorBands = Array(repeating: 0, count: 7)
  }

  private func restartMicMonitor() {
    suspendMicMonitor()
    startMicMonitor()
  }

  // MARK: - Hotkey Handling (Strictly Locked to Fn + Esc)
  func hotkeyInterrupted() {
    fnPhysicallyDown = false
    invalidatePress(interrupted: true)
  }

  private func invalidatePress(interrupted: Bool) {
    testPressStarted = nil
    fnTestGesture = ""
    guard pressedAt != nil else { return }
    pressedAt = nil
    if let count = resumedClosingCount, !lockedDuringPress {
      finish()
      closingCount = count
    } else if !stopOnRelease && !lockedDuringPress {
      if interrupted && phase == .listening { finish() } else { cancel() }
    }
    resumedClosingCount = nil
    stopOnRelease = false
    lockedDuringPress = false
  }

  func handleKeyEvent(_ event: NSEvent) {
    if event.type == .systemDefined && event.subtype.rawValue != 8 { return }
    if event.type == .keyDown && event.keyCode == HotkeyMonitor.escKeyCode
      && phase.isActiveSession
    {
      SoundEffects.shared.play(.cancel, enabled: soundEnabled)
      cancel()
      VoiceOverAnnouncer.announce("已取消听写")
      return
    }

    guard event.type == .flagsChanged && event.keyCode == HotkeyMonitor.fnKeyCode else {
      guard pressedAt != nil || testPressStarted != nil else { return }
      invalidatePress(interrupted: false)
      return
    }

    let fnDown = event.modifierFlags.contains(.function)
    guard fnDown != fnPhysicallyDown else { return }
    fnPhysicallyDown = fnDown
    let unmodified = event.modifierFlags.intersection([.command, .control, .shift, .option]).isEmpty
    if fnDown && !unmodified { return }

    // When the user is actively on the Settings Fn Test card inside Murmur, show live visual feedback without burning a Gemini session.
    if settingsFnTestActive && settingsWindowIsKey() && phase == .idle {
      if fnDown {
        testPressStarted = event.timestamp
        fnTestGesture = "hold"
        SoundEffects.shared.play(.start, enabled: soundEnabled)
      } else if let start = testPressStarted {
        testPressStarted = nil
        fnTestGesture = event.timestamp > start + 0.30 ? "ptt" : "handsfree"
        SoundEffects.shared.play(.stop, enabled: soundEnabled)
      }
      return
    }

    testPressStarted = nil
    if fnDown {
      guard phase != .delivering, holdingOverflow == nil, pressedAt == nil else { return }
      if previewActive { cancel() }
      pressedAt = event.timestamp
      resumedClosingCount = phase == .finalizing ? closingCount : nil
      lockedDuringPress = false
      stopOnRelease = (phase == .listening && handsFree)
      if !stopOnRelease {
        begin(resume: phase == .finalizing)
      }
    } else if let start = pressedAt {
      pressedAt = nil
      resumedClosingCount = nil
      guard phase == .listening else { return }
      if lockedDuringPress {
        handsFree = true
      } else if stopOnRelease || event.timestamp > start + 0.30 {
        finish()
      } else {
        handsFree = true
        SoundEffects.shared.play(.lockHandsFree, enabled: soundEnabled)
        VoiceOverAnnouncer.announce("已锁定免提听写")
      }
    }
  }

  // MARK: - Session Lifecycle
  func prepareTranscript(resume: Bool) -> GeminiClient? {
    if resume, phase == .finalizing, let live = session {
      generation += 1
      settleWorkItem?.cancel()
      live.resumeAudio()
      return live
    }
    teardown()
    if !resume { reviewID = nil }
    prefix = resume ? final + interim : ""
    final = prefix
    interim = ""
    lastVoice = .distantPast
    lastConfirmation = .distantPast
    expires = Date().addingTimeInterval(300)
    return nil
  }

  func begin(resume: Bool = false) {
    guard phase != .delivering, holdingOverflow == nil else { return }
    stopCapsulePreview()
    suspendMicMonitor()
    let live = prepareTranscript(resume: resume)
    message = ""

    guard hasAPIKey || !keyStatusLoaded || live != nil else {
      showNotice(.missingKey)
      return
    }
    guard AVCaptureDevice.authorizationStatus(for: .audio) == .authorized else {
      micAuthorized = false
      if resume && !(final + interim).isEmpty {
        enterReview("麦克风未授权")
      } else {
        showNotice(.missingMic)
      }
      return
    }

    if !resume { focus = FocusSnapshot.current() }
    clipboardRoute = (focus == nil)
    phase = .listening
    handsFree = false

    let client = live ?? GeminiClient(mode: mode)
    if live == nil { attach(client) }

    let audio = AudioCapture()
    capture = audio
    let deviceUID = selectedMicUID.isEmpty ? nil : selectedMicUID
    do {
      try audio.start(sampleRate: GeminiClient.sampleRate, deviceUID: deviceUID) {
        [weak self, weak client] data, rms, newBands in
        let voiceAt = rms > 0.012 ? Date() : nil
        DispatchQueue.main.async {
          guard let self, let client, self.session === client, !client.ending else { return }
          if let voiceAt { self.lastVoice = voiceAt }
          client.appendAudio(data)
          if self.phase == .listening {
            let scaled = min(1.0, rms * 10.0)
            self.level = self.level * 0.35 + scaled * 0.65
            self.bands = zip(self.bands, newBands).map { old, new in old * 0.38 + new * 0.62 }
          }
        }
      }

      if live == nil {
        Task { @MainActor [weak self, weak client] in
          let apiKey = await Task.detached(priority: .userInitiated) { KeychainStore.readKey() }
            .value
          guard let self, let client, self.session === client else { return }
          self.keyStatusLoaded = true
          guard !apiKey.isEmpty else {
            self.hasAPIKey = false
            if (self.final + self.interim).isEmpty {
              self.showNotice(.missingKey)
            } else {
              self.enterReview("无法读取密钥")
            }
            return
          }
          self.hasAPIKey = true
          await client.run(key: apiKey)
        }
      }

      // Delay HUD appearance by 110ms so fast Fn+Arrow/Delete combos never flash the capsule.
      let token = generation
      DispatchQueue.main.asyncAfter(deadline: .now() + 0.11) { [weak self] in
        guard let self, self.generation == token, self.phase == .listening else { return }
        if !self.handsFree { SoundEffects.shared.play(.start, enabled: self.soundEnabled) }
        self.showCapsule()
        VoiceOverAnnouncer.announce(self.handsFree ? "开始免提听写" : "开始听写")
      }
    } catch {
      enterReview(error.localizedDescription)
    }
  }

  func attach(_ client: GeminiClient) {
    session = client
    recordingMode = client.mode
    client.onEndSent = { [weak self, weak client] in
      guard let self, let client, self.session === client, self.phase == .finalizing else { return }
      let token = self.generation
      // If everything is already settled cleanly when audioStreamEnd goes out, settle swiftly.
      if self.tailConfirmed {
        self.scheduleSettleDelivery(for: client)
      }
      // Hard natural observation window (1.8s after audioStreamEnd).
      DispatchQueue.main.asyncAfter(deadline: .now() + 1.8) { [weak self, weak client] in
        guard let self, let client, self.session === client, self.generation == token,
          self.phase == .finalizing
        else {
          return
        }
        self.concludeObservation()
      }
    }

    client.onEvent = { [weak self, weak client] event in
      guard let self, let client, self.session === client else { return }
      switch event {
      case .ready:
        break
      case .interim(let text):
        self.settleWorkItem?.cancel()
        self.interim = text
      case .finalAppend(let text):
        self.lastConfirmation = Date()
        self.final += text
        self.interim = ""
        if self.phase == .finalizing && client.endSent && !self.final.isEmpty {
          self.scheduleSettleDelivery(for: client)
        }
      case .finalReplace(let text):
        self.lastConfirmation = Date()
        self.final = self.prefix + text
        self.interim = ""
        if self.phase == .finalizing && client.endSent && !self.final.isEmpty {
          self.scheduleSettleDelivery(for: client)
        }
      case .turnComplete:
        if self.phase == .finalizing && client.endSent && self.tailConfirmed {
          self.scheduleSettleDelivery(for: client)
        }
      case .error(let reason):
        self.enterReview(reason)
      }
    }
  }

  private var tailConfirmed: Bool {
    !final.isEmpty && interim.isEmpty && lastConfirmation >= lastVoice
  }

  func concludeObservation() {
    guard phase == .finalizing else { return }
    if tailConfirmed || (final.isEmpty && interim.isEmpty && lastVoice == .distantPast) {
      deliver()
    } else {
      enterReview("尾句尚未确认")
    }
  }

  private func scheduleSettleDelivery(for client: GeminiClient) {
    settleWorkItem?.cancel()
    let work = DispatchWorkItem { [weak self, weak client] in
      guard let self, let client, self.session === client, self.phase == .finalizing else { return }
      if self.tailConfirmed {
        self.deliver()
      }
    }
    settleWorkItem = work
    DispatchQueue.main.asyncAfter(deadline: .now() + 0.5, execute: work)
  }

  func applicationActivated(_ pid: pid_t) {
    guard phase.isActiveSession || phase == .review, let focus, pid != focus.app else { return }
    // Clicking Murmur's own capsule does not invalidate external focus.
    if pid == ProcessInfo.processInfo.processIdentifier { return }
    self.focus = nil
    clipboardRoute = true
  }

  func checkFocus() {
    guard phase.isActiveSession || phase == .review, let focus else { return }
    if !focus.matches() {
      // Do not treat interacting with Murmur's own panel as leaving focus.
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
    if previewActive {
      cancel()
      return
    }
    phase = .finalizing
    SoundEffects.shared.play(.stop, enabled: soundEnabled)
    closingCount = clipboard.board.changeCount
    capture?.stop()
    capture = nil
    level = 0
    bands = Array(repeating: 0, count: 7)

    let token = generation
    if let client = session {
      DispatchQueue.main.async { [weak self, weak client] in
        guard let self, let client, self.generation == token, self.session === client,
          self.phase == .finalizing
        else {
          return
        }
        client.finish()
      }
    }

    DispatchQueue.main.asyncAfter(deadline: .now() + 15) { [weak self] in
      guard let self, self.generation == token, self.phase == .finalizing,
        self.session?.endSent != true
      else { return }
      self.enterReview("连接超时")
    }
  }

  func deliver() {
    let text = final.trimmingCharacters(in: .whitespacesAndNewlines)
    guard !text.isEmpty else {
      if lastVoice == .distantPast {
        // Pure accidental short press with silence: vanish cleanly without nagging.
        cancel()
      } else {
        enterReview("未识别到文字")
      }
      return
    }
    final = text

    checkFocus()

    // Respect newer manual Cmd+C made by user while finalizing.
    guard closingCount == clipboard.board.changeCount else {
      complete(.saved)
      return
    }

    guard let pasteGeneration = clipboard.write(text, ifUnchangedSince: closingCount) else {
      complete(.saved)
      return
    }

    guard let focus else {
      complete(.clipboard)
      return
    }

    let expected = focus.expectedValue(afterInserting: text)
    guard focus.strategy == .blindPaste || expected != nil, focus.matches(),
      clipboard.board.changeCount == pasteGeneration, focus.paste()
    else {
      complete(clipboard.board.changeCount == pasteGeneration ? .clipboard : .saved)
      return
    }
    teardown()
    let token = generation
    phase = .delivering

    let restoreDelay: TimeInterval = focus.strategy == .axVerified ? 0.22 : 0.26
    DispatchQueue.main.asyncAfter(deadline: .now() + restoreDelay) { [weak self] in
      guard let self, self.generation == token, self.phase == .delivering else { return }
      let verified = focus.verifyInsertion(expected: expected, insertedText: text)
      if verified {
        self.clipboard.restore(ifOwnedBy: pasteGeneration)
        self.complete(.cursor)
      } else {
        let dest: DeliveryDestination =
          self.clipboard.board.changeCount == pasteGeneration ? .clipboard : .saved
        self.complete(dest)
      }
    }
  }

  func complete(_ destination: DeliveryDestination) {
    store(final, destination)
    teardown()
    phase = .success
    clipboardRoute = (destination != .cursor)
    if clipboardRoute {
      SoundEffects.shared.play(.copied, enabled: soundEnabled)
    }
    VoiceOverAnnouncer.announce(clipboardRoute ? "已拷贝到剪贴板" : "已写入光标")

    let holdDelay: TimeInterval = clipboardRoute ? 0.44 : 0
    panel?.dismiss(after: holdDelay, duration: 0.18)
    let token = generation
    DispatchQueue.main.asyncAfter(deadline: .now() + holdDelay + 0.20) { [weak self] in
      guard let self, token == self.generation else { return }
      self.cancel()
    }
  }

  func enterReview(_ reason: String) {
    teardown()
    phase = .review
    message = reason
    let combined = (final + interim).trimmingCharacters(in: .whitespacesAndNewlines)
    if !combined.isEmpty {
      store(combined, .review)
    }
    showCapsule()
    VoiceOverAnnouncer.announce(reason.isEmpty ? "已保存待核对草稿" : "待核对：\(reason)")
  }

  // MARK: - Draft Vault (3 delivered + 2 review slots, 24h TTL)
  func store(_ text: String, _ destination: DeliveryDestination) {
    prune()
    let draft = Draft(text: text, destination: destination, mode: recordingMode ?? mode)
    if let reviewID {
      drafts.removeAll { $0.id == reviewID }
      self.reviewID = nil
    }
    if draft.isReview && drafts.filter(\.isReview).count >= 2 {
      holdingOverflow = draft
      persist()
      return
    }
    drafts.insert(draft, at: 0)
    if draft.isReview { reviewID = draft.id }
    trimDeliveredSlots()
    persist()
  }

  @discardableResult
  private func trimDeliveredSlots() -> Bool {
    let oldCount = drafts.count
    let keepDelivered = Set(drafts.filter { !$0.isReview }.prefix(3).map(\.id))
    drafts.removeAll { !$0.isReview && !keepDelivered.contains($0.id) }
    return oldCount != drafts.count
  }

  func resolveOverflow(copyOld: Bool) {
    guard let pending = holdingOverflow, let oldest = drafts.last(where: \.isReview) else { return }
    if copyOld && clipboard.write(oldest.text) == nil { return }
    drafts.removeAll { $0.id == oldest.id }
    drafts.insert(pending, at: 0)
    if phase == .review { reviewID = pending.id }
    holdingOverflow = nil
    persist()
  }

  func prune() {
    let cutoff = Date().addingTimeInterval(-86_400)
    let originalCount = drafts.count
    if drafts.contains(where: { $0.date <= cutoff }) {
      drafts.removeAll { $0.date <= cutoff }
    }
    if let pending = holdingOverflow {
      if pending.date <= cutoff {
        holdingOverflow = nil
      } else if drafts.filter(\.isReview).count < 2 {
        drafts.insert(pending, at: 0)
        holdingOverflow = nil
        if phase == .review { reviewID = pending.id }
      }
      if holdingOverflow == nil {
        persist()
        return
      }
    }
    if originalCount != drafts.count { persist() }
  }

  func editDraft(_ id: UUID, text: String) {
    guard let idx = drafts.firstIndex(where: { $0.id == id && $0.isReview }) else { return }
    drafts[idx].text = text
    if reviewID == id && phase == .review {
      final = text
      interim = ""
    }
    persist()
  }

  func clearDeliveredDrafts() {
    let originalCount = drafts.count
    drafts.removeAll { !$0.isReview }
    if drafts.count != originalCount { persist() }
  }

  func clearDrafts() {
    drafts.removeAll()
    holdingOverflow = nil
    reviewID = nil
    if phase == .review { cancel() }
    persist()
  }

  func persist() {
    let archive = DraftArchive(drafts: drafts, pending: holdingOverflow)
    if let data = try? JSONEncoder().encode(archive) {
      defaults.set(data, forKey: "drafts")
    }
  }

  // MARK: - Teardown & Presentation
  func shutdown() {
    hotkey.invalidate()
    maintenanceTimer?.invalidate()
    maintenanceTimer = nil
    for observer in observers {
      NotificationCenter.default.removeObserver(observer)
      NSWorkspace.shared.notificationCenter.removeObserver(observer)
    }
    observers.removeAll()
    installed = false
    stopMicMonitor()
    let text = (final + interim).trimmingCharacters(in: .whitespacesAndNewlines)
    if !previewActive && !text.isEmpty {
      if phase.isActiveSession {
        store(text, .review)
      } else if phase == .delivering {
        store(text, .saved)
      }
    }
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
    stopCapsulePreview()
    teardown()
    pressedAt = nil
    resumedClosingCount = nil
    stopOnRelease = false
    lockedDuringPress = false
    focus = nil
    recordingMode = nil
    panel?.orderOut(nil)
    phase = .idle
    handsFree = false
    reviewID = nil
    final = ""
    interim = ""
    level = 0
    bands = Array(repeating: 0, count: 7)
    if monitorRequested { startMicMonitor() }
  }

  func showCapsule() {
    if panel == nil { panel = CapsulePanel(self) }
    panel?.present()
  }

  func resetCapsulePosition() {
    defaults.removeObject(forKey: "hudX")
    defaults.removeObject(forKey: "hudY")
    panel?.recenter()
  }

  func showNotice(_ kind: NoticeKind) {
    teardown()
    phase = .notice(kind)
    let noticeAnnouncement: String =
      switch kind {
      case .missingKey: "未配置 Gemini 密钥，请打开设置"
      case .missingMic: "需要麦克风权限，请打开设置"
      case .missingAccessibility: "需要辅助功能权限，请打开设置"
      }
    VoiceOverAnnouncer.announce(noticeAnnouncement)
    let token = generation
    if pressedAt != nil {
      DispatchQueue.main.asyncAfter(deadline: .now() + 0.11) { [weak self] in
        guard let self, self.generation == token else { return }
        self.showCapsule()
      }
    } else {
      showCapsule()
    }
    DispatchQueue.main.asyncAfter(deadline: .now() + 2.4) { [weak self] in
      guard let self, self.generation == token else { return }
      self.cancel()
    }
  }

  // MARK: - Live Desktop Capsule Sandbox Preview (for Settings)
  func toggleCapsulePreview() {
    if previewActive {
      stopCapsulePreview()
      cancel()
      return
    }
    guard phase == .idle else { return }
    suspendMicMonitor()
    previewActive = true
    phase = .listening
    handsFree = true
    clipboardRoute = false
    final = ""
    interim = ""
    showCapsule()

    previewTask = Task { @MainActor [weak self] in
      guard let self else { return }
      let script: [(String, String, UInt64)] = [
        ("", "嗯，", 520),
        ("嗯，", "先别动生产环境，", 650),
        ("嗯，先别动生产环境，", "等我确认完测试数据", 750),
        ("嗯，先别动生产环境，等我确认完测试数据", "再灰度发布。", 900),
        ("嗯，先别动生产环境，等我确认完测试数据再灰度发布。", "", 1400),
      ]
      while !Task.isCancelled && self.previewActive {
        for (f, i, delayMs) in script {
          guard !Task.isCancelled && self.previewActive else { break }
          self.final = f
          self.interim = i
          let steps = max(1, Int(delayMs / 50))
          for s in 0..<steps {
            guard !Task.isCancelled && self.previewActive else { break }
            let t = Double(s) * 0.25
            let speaking = !i.isEmpty
            self.level = speaking ? (0.45 + 0.35 * abs(sin(t * 1.4))) : 0.04
            self.bands = (0..<7).map { idx in
              speaking
                ? max(0.08, min(0.95, 0.35 + 0.45 * abs(sin(t * 1.6 + Double(idx) * 0.7))))
                : 0.03
            }
            try? await Task.sleep(for: .milliseconds(50))
          }
        }
      }
    }
  }

  func stopCapsulePreview() {
    previewActive = false
    previewTask?.cancel()
    previewTask = nil
  }
}
