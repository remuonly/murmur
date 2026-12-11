import AppKit

enum SplitHoverZone: Equatable, Sendable {
  case none
  case dismiss
  case copy
}

struct CapsuleVisualState: Equatable, Sendable {
  var phase: DictationPhase = .idle
  var handsFree: Bool = false
  var clipboardRoute: Bool = false
  var level: Double = 0

  /// Plan 4B (Frameless Whisper · Dot-Grammar Native):
  /// Uniform 64 × 28 pt frameless telemetry footprint across every phase — zero window resize
  /// jitter, zero box border, zero outer glow, and 100% zero text.
  var pillSize: CGSize {
    CGSize(width: 64, height: 28)
  }
}

// MARK: - Non-Activating Frameless Floating HUD Panel
@MainActor
final class CapsulePanel: NSPanel {
  /// Small canvas margin around `pillSize` so the tight per-glyph contact shadow never clips.
  static let shadowMargin: CGFloat = 8
  static let defaultBottomInset: CGFloat = 28

  var onClickNotice: (() -> Void)?
  var onConfirmPendingCopy: (() -> Void)?
  var onDismissPendingCopy: (() -> Void)?

  private let defaults: UserDefaults
  private var presentation = 0
  private var pendingDismissWork: DispatchWorkItem?
  private let capsuleView = OpticalCapsuleView()

  override var canBecomeKey: Bool { false }
  override var canBecomeMain: Bool { false }

  init(defaults: UserDefaults = .standard) {
    self.defaults = defaults
    let initialPill = CapsuleVisualState().pillSize
    let frameSize = CGSize(
      width: initialPill.width + Self.shadowMargin * 2,
      height: initialPill.height + Self.shadowMargin * 2
    )
    super.init(
      contentRect: NSRect(origin: .zero, size: frameSize),
      styleMask: [.borderless, .nonactivatingPanel],
      backing: .buffered,
      defer: false
    )
    isOpaque = false
    backgroundColor = .clear
    hasShadow = false
    level = .floating
    hidesOnDeactivate = false
    isMovableByWindowBackground = false
    collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .stationary]

    capsuleView.frame = NSRect(origin: .zero, size: frameSize)
    capsuleView.autoresizingMask = [.width, .height]
    capsuleView.onClickNotice = { [weak self] in self?.onClickNotice?() }
    capsuleView.onConfirmPendingCopy = { [weak self] in self?.onConfirmPendingCopy?() }
    capsuleView.onDismissPendingCopy = { [weak self] in self?.onDismissPendingCopy?() }
    capsuleView.onDragFinished = { [weak self] in
      self?.clampToCurrentScreen()
      self?.persistCurrentOffset()
    }
    contentView = capsuleView
  }

  func sync(with engine: DictationEngine) {
    let state = CapsuleVisualState(
      phase: engine.phase,
      handsFree: engine.handsFree,
      clipboardRoute: engine.clipboardRoute,
      level: engine.level
    )
    apply(state)
  }

  func apply(_ state: CapsuleVisualState) {
    let enteringActiveOrPersistent: Bool
    switch state.phase {
    case .listening, .finalizing, .delivering, .awaitingCopy:
      enteringActiveOrPersistent = true
    default:
      enteringActiveOrPersistent = false
    }
    if enteringActiveOrPersistent {
      // Cancel any previous feedback/notice fade-out immediately so a quick re-press during the
      // 95ms flash-guard window never dims the fresh session before `present()` runs.
      cancelPendingDismiss(restoreAlphaIfVisible: true)
    }
    capsuleView.state = state
    let pill = state.pillSize
    let targetSize = CGSize(
      width: ceil(pill.width + Self.shadowMargin * 2),
      height: ceil(pill.height + Self.shadowMargin * 2)
    )
    fit(targetSize)
  }

  func updateAudioLevel(_ level: Double) {
    capsuleView.updateLevel(level)
  }

  private func targetScreen() -> NSScreen? {
    NSScreen.screens.first(where: { NSMouseInRect(NSEvent.mouseLocation, $0.frame, false) })
      ?? NSScreen.main
  }

  func cancelPendingDismiss(restoreAlphaIfVisible: Bool = false) {
    pendingDismissWork?.cancel()
    pendingDismissWork = nil
    presentation += 1
    if restoreAlphaIfVisible && isVisible && alphaValue < 0.999 {
      NSAnimationContext.runAnimationGroup { ctx in
        ctx.duration = 0
        animator().alphaValue = 1
      }
      alphaValue = 1
    }
  }

  func present() {
    guard let screen = targetScreen() else { return }
    let area = screen.visibleFrame
    if !isVisible {
      let dx = defaults.double(forKey: "hudX")
      let dy = defaults.double(forKey: "hudY")
      let origin = clampedOrigin(
        x: area.midX - frame.width / 2 + dx,
        y: area.minY + Self.defaultBottomInset - Self.shadowMargin + dy,
        size: frame.size,
        in: area
      )
      setFrameOrigin(origin)
    }
    cancelPendingDismiss(restoreAlphaIfVisible: false)
    let reduced = NSWorkspace.shared.accessibilityDisplayShouldReduceMotion
    if !isVisible && !reduced {
      alphaValue = 0
      orderFrontRegardless()
      NSAnimationContext.runAnimationGroup { ctx in
        ctx.duration = 0.10
        ctx.timingFunction = CAMediaTimingFunction(name: .easeOut)
        animator().alphaValue = 1
      }
    } else {
      NSAnimationContext.runAnimationGroup { ctx in
        ctx.duration = 0
        animator().alphaValue = 1
      }
      alphaValue = 1
      orderFrontRegardless()
    }
    capsuleView.setPanelVisible(true)
  }

  func hideImmediately() {
    cancelPendingDismiss(restoreAlphaIfVisible: false)
    capsuleView.setPanelVisible(false)
    orderOut(nil)
    alphaValue = 1
  }

  func dismiss(after delay: TimeInterval, duration: TimeInterval) {
    guard isVisible else { return }
    pendingDismissWork?.cancel()
    let token = presentation
    let work = DispatchWorkItem { [weak self] in
      MainActor.assumeIsolated {
        guard let self, self.presentation == token, self.isVisible else { return }
        self.pendingDismissWork = nil
        let dur = NSWorkspace.shared.accessibilityDisplayShouldReduceMotion ? 0 : min(duration, 0.18)
        NSAnimationContext.runAnimationGroup { ctx in
          ctx.duration = dur
          ctx.timingFunction = CAMediaTimingFunction(name: .easeOut)
          self.animator().alphaValue = 0
        }
      }
    }
    pendingDismissWork = work
    DispatchQueue.main.asyncAfter(deadline: .now() + delay, execute: work)
  }

  var hasPendingDismissForTesting: Bool {
    pendingDismissWork != nil
  }

  func recenter() {
    guard let screen = targetScreen() else { return }
    let area = screen.visibleFrame
    let origin = clampedOrigin(
      x: area.midX - frame.width / 2,
      y: area.minY + Self.defaultBottomInset - Self.shadowMargin,
      size: frame.size,
      in: area
    )
    if isVisible && !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion {
      NSAnimationContext.runAnimationGroup { ctx in
        ctx.duration = 0.20
        ctx.timingFunction = CAMediaTimingFunction(name: .easeOut)
        animator().setFrameOrigin(origin)
      }
    } else {
      setFrameOrigin(origin)
    }
  }

  private func clampToCurrentScreen() {
    guard let area = (screen ?? targetScreen())?.visibleFrame else { return }
    let clamped = clampedOrigin(x: frame.origin.x, y: frame.origin.y, size: frame.size, in: area)
    if abs(clamped.x - frame.origin.x) > 0.5 || abs(clamped.y - frame.origin.y) > 0.5 {
      setFrameOrigin(clamped)
    }
  }

  private func fit(_ size: CGSize) {
    guard abs(size.width - frame.width) > 0.5 || abs(size.height - frame.height) > 0.5 else {
      return
    }
    var origin = CGPoint(x: frame.midX - size.width / 2, y: frame.minY)
    if let area = (screen ?? targetScreen())?.visibleFrame {
      origin = clampedOrigin(x: origin.x, y: origin.y, size: size, in: area)
    }
    setFrame(NSRect(origin: origin, size: size), display: true)
  }

  private func clampedOrigin(x: CGFloat, y: CGFloat, size: CGSize, in area: NSRect) -> NSPoint {
    let pad = Self.shadowMargin
    let minX = area.minX - pad + 8
    let maxX = area.maxX - size.width + pad - 8
    let minY = area.minY - pad + 8
    let maxY = area.maxY - size.height + pad - 8
    return NSPoint(
      x: max(minX, min(x, max(minX, maxX))),
      y: max(minY, min(y, max(minY, maxY)))
    )
  }

  func persistCurrentOffset() {
    guard let area = (screen ?? targetScreen())?.visibleFrame else { return }
    defaults.set(frame.midX - area.midX, forKey: "hudX")
    defaults.set(
      frame.minY - (area.minY + Self.defaultBottomInset - Self.shadowMargin), forKey: "hudY")
  }
}

// MARK: - Plan 4B Frameless Whisper View (Dot-Grammar Native)
@MainActor
final class OpticalCapsuleView: NSView {
  private static let silenceSettleEpsilon: Double = 0.002

  var onClickNotice: (() -> Void)?
  var onConfirmPendingCopy: (() -> Void)?
  var onDismissPendingCopy: (() -> Void)?
  var onDragFinished: (() -> Void)?

  var state = CapsuleVisualState() {
    didSet {
      let phaseChanged = oldValue.phase != state.phase
      if phaseChanged {
        phaseGeneration &+= 1
        let now = CACurrentMediaTime()
        canvasView.phaseEnteredAt = now
        lastTickTime = now
        if state.phase != .listening {
          displayLevel = 0
        }
        if state.phase != .awaitingCopy {
          hoverZone = .none
          pressedZone = .none
        }
        if case .notice = state.phase {
          // keep notice hover re-evaluated naturally
        } else {
          hoverNotice = false
          pressedNotice = false
        }
        // Invalidate any in-flight click gesture across phase transitions so releasing a press
        // started in a prior phase never triggers an action in the new phase.
        mouseDownZone = .none
        mouseDownNotice = false
        mouseDownPhaseGeneration = 0
      }
      if phaseChanged || oldValue.handsFree != state.handsFree
        || oldValue.clipboardRoute != state.clipboardRoute
      {
        startAnimatingIfNeeded()
        updateCursorForHover()
        canvasView.needsDisplay = true
      }
    }
  }

  private final class ObserverTokenBox: @unchecked Sendable {
    var token: NSObjectProtocol?
  }

  private var displayLevel: Double = 0
  private var lastTickTime: TimeInterval = CACurrentMediaTime()
  private var phaseGeneration: UInt64 = 0
  private var panelVisible: Bool?
  private let reduceMotionObserver = ObserverTokenBox()
  /// Optional test-only override for `accessibilityDisplayShouldReduceMotion` (nil in production).
  var reduceMotionOverrideForTesting: Bool?

  private var hoverZone: SplitHoverZone = .none {
    didSet {
      if oldValue != hoverZone {
        canvasView.hoverZone = hoverZone
        canvasView.needsDisplay = true
        updateCursorForHover()
      }
    }
  }
  private var pressedZone: SplitHoverZone = .none {
    didSet {
      if oldValue != pressedZone {
        canvasView.pressedZone = pressedZone
        canvasView.needsDisplay = true
      }
    }
  }
  private var hoverNotice: Bool = false {
    didSet {
      if oldValue != hoverNotice {
        canvasView.hoverNotice = hoverNotice
        canvasView.needsDisplay = true
        updateCursorForHover()
      }
    }
  }
  private var pressedNotice: Bool = false {
    didSet {
      if oldValue != pressedNotice {
        canvasView.pressedNotice = pressedNotice
        canvasView.needsDisplay = true
      }
    }
  }

  private let canvasView = FramelessDotCanvasView()
  private var displayTimer: Timer?
  private var currentTimerInterval: TimeInterval?
  private var trackingArea: NSTrackingArea?
  private var isShowingPointingHand = false

  // Unified click + drag state
  private var mouseDownLocation: NSPoint?
  private var mouseDownScreenPoint: NSPoint?
  private var windowOriginAtMouseDown: NSPoint?
  private var mouseDownZone: SplitHoverZone = .none
  private var mouseDownNotice: Bool = false
  private var mouseDownPhaseGeneration: UInt64 = 0
  private var isDraggingWindow = false

  override var mouseDownCanMoveWindow: Bool { false }
  override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

  override init(frame frameRect: NSRect) {
    super.init(frame: frameRect)
    wantsLayer = true
    layer?.masksToBounds = false

    canvasView.wantsLayer = true
    canvasView.providerState = { [weak self] in self?.effectiveState() ?? CapsuleVisualState() }
    canvasView.reduceMotionProvider = { [weak self] in self?.isReduceMotionEnabled ?? false }
    addSubview(canvasView)

    reduceMotionObserver.token = NSWorkspace.shared.notificationCenter.addObserver(
      forName: NSWorkspace.accessibilityDisplayOptionsDidChangeNotification,
      object: nil,
      queue: .main
    ) { [weak self] _ in
      MainActor.assumeIsolated {
        self?.handleAccessibilityOptionsChanged()
      }
    }
  }

  required init?(coder: NSCoder) { nil }

  deinit {
    if let observer = reduceMotionObserver.token {
      NSWorkspace.shared.notificationCenter.removeObserver(observer)
    }
  }

  private var isReduceMotionEnabled: Bool {
    reduceMotionOverrideForTesting ?? NSWorkspace.shared.accessibilityDisplayShouldReduceMotion
  }

  private var isEffectivelyVisible: Bool {
    if let panelVisible { return panelVisible }
    guard let window else { return true }  // Standalone view in unit tests
    return window.isVisible
  }

  func setPanelVisible(_ visible: Bool) {
    panelVisible = visible
    if visible {
      let now = CACurrentMediaTime()
      lastTickTime = now
      startAnimatingIfNeeded()
      canvasView.needsDisplay = true
    } else {
      resetPointerGestureState()
      stopAnimating()
    }
  }

  func handleAccessibilityOptionsChanged() {
    startAnimatingIfNeeded()
    canvasView.needsDisplay = true
  }

  private func resetPointerGestureState() {
    hoverZone = .none
    pressedZone = .none
    hoverNotice = false
    pressedNotice = false
    mouseDownLocation = nil
    mouseDownScreenPoint = nil
    windowOriginAtMouseDown = nil
    mouseDownZone = .none
    mouseDownNotice = false
    mouseDownPhaseGeneration = 0
    isDraggingWindow = false
    updateCursorForHover()
  }

  private func effectiveState() -> CapsuleVisualState {
    var copy = state
    copy.level = canvasView.fixedTime != nil ? state.level : displayLevel
    return copy
  }

  override func updateTrackingAreas() {
    super.updateTrackingAreas()
    if let trackingArea {
      removeTrackingArea(trackingArea)
    }
    let area = NSTrackingArea(
      rect: bounds,
      options: [.mouseEnteredAndExited, .mouseMoved, .activeAlways, .inVisibleRect],
      owner: self,
      userInfo: nil
    )
    addTrackingArea(area)
    trackingArea = area
  }

  override func layout() {
    super.layout()
    canvasView.frame = bounds
    canvasView.needsDisplay = true
  }

  func updateLevel(_ level: Double) {
    let clamped = min(1.0, max(0.0, level))
    state.level = clamped
    guard state.phase == .listening else { return }
    if isReduceMotionEnabled {
      if abs(displayLevel - clamped) > Self.silenceSettleEpsilon {
        displayLevel = clamped
        canvasView.needsDisplay = true
      }
      return
    }
    if clamped > Self.silenceSettleEpsilon && displayTimer == nil && isEffectivelyVisible {
      lastTickTime = CACurrentMediaTime()
      startAnimatingIfNeeded()
    }
  }

  /// Frame-rate-independent exponential smoothing matching the 60fps reference constants
  /// (`attack = 0.30`, `release = 0.15` per 1/60s tick).
  static func smoothedLevel(current: Double, target: Double, dt: TimeInterval) -> Double {
    let clampedDt = min(max(dt, 0.0), 0.1)
    guard clampedDt > 0 else { return current }
    let refStep = 1.0 / 60.0
    let baseAlpha = target > current ? 0.30 : 0.15
    let alpha = 1.0 - pow(1.0 - baseAlpha, clampedDt / refStep)
    return current + (target - current) * alpha
  }

  /// Adaptive frame interval (restrained & zero-idle-CPU):
  /// - 0 fps when window is hidden or Reduce Motion is enabled
  /// - 60 fps during `.listening` while voice energy is active (auto-parks at 0 fps once settled to silence)
  /// - 60 fps during `.finalizing` / `.delivering`
  /// - 60 fps briefly during `.awaitingCopy` (0.16s), `.feedback` (0.18s), `.empty` (0.16s) settle
  /// - nil (0 fps) when `.idle`, `.notice` (static), or settled states
  private func desiredFrameInterval(now: TimeInterval = CACurrentMediaTime())
    -> TimeInterval?
  {
    guard isEffectivelyVisible, !isReduceMotionEnabled else { return nil }
    let elapsed = max(0, now - canvasView.phaseEnteredAt)
    switch state.phase {
    case .idle, .notice:
      return nil
    case .listening:
      let silentSettled =
        state.level <= Self.silenceSettleEpsilon && displayLevel <= Self.silenceSettleEpsilon
      return silentSettled ? nil : (1.0 / 60.0)
    case .finalizing, .delivering:
      return 1.0 / 60.0
    case .awaitingCopy:
      return elapsed < 0.16 ? (1.0 / 60.0) : nil
    case .feedback:
      return elapsed < 0.18 ? (1.0 / 60.0) : nil
    case .empty:
      return elapsed < 0.16 ? (1.0 / 60.0) : nil
    }
  }

  /// Exposed for unit testing of adaptive FPS throttling and zero-FPS idle stop.
  var currentAnimationInterval: TimeInterval? { currentTimerInterval }

  func startAnimatingIfNeeded() {
    let targetInterval = desiredFrameInterval()
    if let interval = targetInterval {
      if displayTimer != nil, let cur = currentTimerInterval, abs(cur - interval) < 0.0005 {
        return
      }
      displayTimer?.invalidate()
      currentTimerInterval = interval
      lastTickTime = CACurrentMediaTime()
      let timer = Timer(timeInterval: interval, repeats: true) { [weak self] _ in
        MainActor.assumeIsolated {
          self?.tickFrame()
        }
      }
      displayTimer = timer
      RunLoop.main.add(timer, forMode: .common)
    } else {
      stopAnimating()
      displayLevel = state.phase == .listening ? state.level : 0
      canvasView.needsDisplay = true
    }
  }

  private func tickFrame(now: TimeInterval = CACurrentMediaTime()) {
    let dt = max(0, now - lastTickTime)
    lastTickTime = now
    let target = state.phase == .listening ? state.level : 0
    displayLevel = Self.smoothedLevel(current: displayLevel, target: target, dt: dt)
    if target <= Self.silenceSettleEpsilon && displayLevel <= Self.silenceSettleEpsilon {
      displayLevel = 0
    }
    canvasView.needsDisplay = true

    let nextInterval = desiredFrameInterval(now: now)
    if nextInterval != currentTimerInterval {
      startAnimatingIfNeeded()
    }
  }

  func stopAnimating() {
    displayTimer?.invalidate()
    displayTimer = nil
    currentTimerInterval = nil
  }

  // MARK: - Pointer Hover, Click & Drag Handling
  private func hitTestZone(at windowPoint: NSPoint) -> SplitHoverZone {
    guard state.phase == .awaitingCopy else { return .none }
    let local = convert(windowPoint, from: nil)
    let zones = canvasView.awaitingCopyHitRects(in: bounds)
    if zones.copy.contains(local) { return .copy }
    if zones.dismiss.contains(local) { return .dismiss }
    return .none
  }

  private func hitTestNotice(at windowPoint: NSPoint) -> Bool {
    guard case .notice = state.phase else { return false }
    let local = convert(windowPoint, from: nil)
    return canvasView.noticeHitRect(in: bounds).contains(local)
  }

  private func updateHover(at windowPoint: NSPoint) {
    if state.phase == .awaitingCopy {
      hoverZone = hitTestZone(at: windowPoint)
      hoverNotice = false
    } else if case .notice = state.phase {
      hoverZone = .none
      hoverNotice = hitTestNotice(at: windowPoint)
    } else {
      hoverZone = .none
      hoverNotice = false
    }
  }

  private func updateCursorForHover() {
    let shouldPoint: Bool
    if state.phase == .awaitingCopy && hoverZone != .none {
      shouldPoint = true
    } else if case .notice = state.phase, hoverNotice {
      shouldPoint = true
    } else {
      shouldPoint = false
    }
    if shouldPoint {
      NSCursor.pointingHand.set()
      isShowingPointingHand = true
    } else if isShowingPointingHand {
      NSCursor.arrow.set()
      isShowingPointingHand = false
    }
  }

  override func mouseEntered(with event: NSEvent) {
    updateHover(at: event.locationInWindow)
  }

  override func mouseMoved(with event: NSEvent) {
    updateHover(at: event.locationInWindow)
  }

  override func mouseExited(with event: NSEvent) {
    hoverZone = .none
    hoverNotice = false
    if !isDraggingWindow {
      pressedZone = .none
      pressedNotice = false
    }
  }

  override func mouseDown(with event: NSEvent) {
    handlePointerDown(windowPoint: event.locationInWindow, screenPoint: NSEvent.mouseLocation)
  }

  override func mouseDragged(with event: NSEvent) {
    handlePointerDragged(screenPoint: NSEvent.mouseLocation)
  }

  override func mouseUp(with event: NSEvent) {
    handlePointerUp(windowPoint: event.locationInWindow)
  }

  func handlePointerDown(windowPoint: NSPoint, screenPoint: NSPoint = .zero) {
    mouseDownLocation = windowPoint
    mouseDownScreenPoint = screenPoint
    windowOriginAtMouseDown = window?.frame.origin
    mouseDownPhaseGeneration = phaseGeneration
    isDraggingWindow = false
    if state.phase == .awaitingCopy {
      let zone = hitTestZone(at: windowPoint)
      hoverZone = zone
      pressedZone = zone
      mouseDownZone = zone
      mouseDownNotice = false
    } else if case .notice = state.phase {
      let inside = hitTestNotice(at: windowPoint)
      hoverNotice = inside
      pressedNotice = inside
      mouseDownNotice = inside
      mouseDownZone = .none
    } else {
      mouseDownZone = .none
      mouseDownNotice = false
    }
  }

  func handlePointerDragged(screenPoint: NSPoint) {
    guard let startScreen = mouseDownScreenPoint else { return }
    let dx = screenPoint.x - startScreen.x
    let dy = screenPoint.y - startScreen.y
    if !isDraggingWindow && hypot(dx, dy) >= 4.0 {
      isDraggingWindow = true
      pressedZone = .none
      pressedNotice = false
    }
    if isDraggingWindow, let startOrigin = windowOriginAtMouseDown {
      window?.setFrameOrigin(NSPoint(x: startOrigin.x + dx, y: startOrigin.y + dy))
    }
  }

  /// Strict down-and-up zone agreement: an action fires ONLY when mouseDown and mouseUp hit the
  /// exact same non-empty zone within the same phase presentation and no drag occurred.
  func handlePointerUp(windowPoint: NSPoint) {
    let wasDragging = isDraggingWindow
    let start = mouseDownLocation
    let initialZone = mouseDownZone
    let initialNotice = mouseDownNotice
    let downPhaseGen = mouseDownPhaseGeneration

    mouseDownLocation = nil
    mouseDownScreenPoint = nil
    windowOriginAtMouseDown = nil
    mouseDownZone = .none
    mouseDownNotice = false
    mouseDownPhaseGeneration = 0
    isDraggingWindow = false
    pressedZone = .none
    pressedNotice = false

    if wasDragging {
      onDragFinished?()
      return
    }

    guard let start, downPhaseGen == phaseGeneration else { return }
    let dx = abs(windowPoint.x - start.x)
    let dy = abs(windowPoint.y - start.y)
    guard dx < 4 && dy < 4 else { return }

    if state.phase == .awaitingCopy {
      let releaseZone = hitTestZone(at: windowPoint)
      guard initialZone != .none, releaseZone == initialZone else { return }
      switch releaseZone {
      case .copy:
        onConfirmPendingCopy?()
      case .dismiss:
        onDismissPendingCopy?()
      case .none:
        break
      }
    } else if case .notice = state.phase {
      if initialNotice && hitTestNotice(at: windowPoint) {
        onClickNotice?()
      }
    }
  }

  /// Exposed for unit testing of awaiting-copy hit zone geometry.
  func awaitingCopyHitRectsForTesting() -> (dismiss: NSRect, copy: NSRect) {
    canvasView.awaitingCopyHitRects(in: bounds)
  }

  /// Renders a deterministic Retina snapshot for automated visual verification tests.
  func renderSnapshot(
    state: CapsuleVisualState,
    time: TimeInterval = 0.85,
    phaseElapsed: TimeInterval = 0.28,
    hoverZone: SplitHoverZone = .none,
    hoverNotice: Bool = false
  ) -> NSBitmapImageRep? {
    self.state = state
    self.displayLevel = state.level
    self.hoverZone = hoverZone
    self.hoverNotice = hoverNotice
    stopAnimating()
    let pill = state.pillSize
    let pad = CapsulePanel.shadowMargin
    let total = CGSize(width: pill.width + pad * 2, height: pill.height + pad * 2)
    frame = NSRect(origin: .zero, size: total)
    canvasView.fixedTime = time
    canvasView.phaseEnteredAt = time - phaseElapsed
    canvasView.hoverZone = hoverZone
    canvasView.hoverNotice = hoverNotice
    layoutSubtreeIfNeeded()

    guard
      let rep = NSBitmapImageRep(
        bitmapDataPlanes: nil,
        pixelsWide: Int(total.width * 2),
        pixelsHigh: Int(total.height * 2),
        bitsPerSample: 8,
        samplesPerPixel: 4,
        hasAlpha: true,
        isPlanar: false,
        colorSpaceName: .deviceRGB,
        bytesPerRow: 0,
        bitsPerPixel: 0
      )
    else { return nil }
    rep.size = total
    NSGraphicsContext.saveGraphicsState()
    if let ctx = NSGraphicsContext(bitmapImageRep: rep) {
      NSGraphicsContext.current = ctx
      cacheDisplay(in: bounds, to: rep)
    }
    NSGraphicsContext.restoreGraphicsState()
    canvasView.fixedTime = nil
    return rep
  }
}

// MARK: - Plan 4B Dot-Grammar Native Frameless Canvas (Zero Scrim, Zero Outer Glow)
@MainActor
private final class FramelessDotCanvasView: NSView {
  var providerState: () -> CapsuleVisualState = { CapsuleVisualState() }
  var reduceMotionProvider: () -> Bool = {
    NSWorkspace.shared.accessibilityDisplayShouldReduceMotion
  }
  var fixedTime: TimeInterval?
  var phaseEnteredAt: TimeInterval = CACurrentMediaTime()
  var hoverZone: SplitHoverZone = .none
  var pressedZone: SplitHoverZone = .none
  var hoverNotice: Bool = false
  var pressedNotice: Bool = false

  override var isFlipped: Bool { false }

  /// Forgiving invisible hit zones centered on the left captured dot (`x = -9.5`) and
  /// right copy glyph (`x = +8.5`) with an explicit 4pt neutral deadzone between them so
  /// slight horizontal pointer jitter never crosses between copy and destructive dismiss.
  func awaitingCopyHitRects(in containerBounds: NSRect) -> (dismiss: NSRect, copy: NSRect) {
    let cx = containerBounds.midX
    let cy = containerBounds.midY
    return (
      dismiss: NSRect(x: cx - 24, y: cy - 14, width: 20, height: 28),
      copy: NSRect(x: cx, y: cy - 14, width: 24, height: 28)
    )
  }

  func noticeHitRect(in containerBounds: NSRect) -> NSRect {
    let cx = containerBounds.midX
    let cy = containerBounds.midY
    return NSRect(x: cx - 24, y: cy - 14, width: 48, height: 28)
  }

  override func draw(_ dirtyRect: NSRect) {
    guard let ctx = NSGraphicsContext.current?.cgContext else { return }
    let state = providerState()
    if state.phase == .idle { return }

    let t = fixedTime ?? CACurrentMediaTime()
    let elapsed = max(0, t - phaseEnteredAt)
    let reduced = fixedTime == nil && reduceMotionProvider()

    let cx = bounds.midX
    let cy = bounds.midY

    // Pure frameless matte glyphs — zero backdrop oval, zero outer glow, zero hard outline.
    // Balanced solid ink delivers crisp contrast on both dark and white windows, paired with a
    // barely-there 1.1pt contact shadow that adds natural depth without looking bordered or blurry.
    switch state.phase {
    case .listening:
      drawListening(state: state, cx: cx, cy: cy, time: t, reduced: reduced, ctx: ctx)
    case .finalizing, .delivering:
      drawFinalizing(cx: cx, cy: cy, time: t, reduced: reduced, ctx: ctx)
    case .awaitingCopy:
      drawAwaitingCopy(cx: cx, cy: cy, elapsed: elapsed, reduced: reduced, ctx: ctx)
    case .feedback:
      drawCompletion(cx: cx, cy: cy, elapsed: elapsed, reduced: reduced, ctx: ctx)
    case .empty:
      drawEmpty(cx: cx, cy: cy, elapsed: elapsed, reduced: reduced, ctx: ctx)
    case .notice(let signal):
      drawNotice(signal: signal, cx: cx, cy: cy, ctx: ctx)
    case .idle:
      break
    }
  }

  // MARK: - Balanced Dual-Surface Matte Ink (Zero Hard Outline, Zero Halo)
  // Geometrically balanced around mid-high luminance at near-100% solidity so every state stays
  // clearly legible on pure black, dark editors, light UI, and pure white alike.
  private func applyContactShadow(_ ctx: CGContext, alpha: CGFloat) {
    ctx.setShadow(
      offset: CGSize(width: 0, height: -0.4),
      blur: 1.1,
      color: NSColor(red: 0, green: 0, blue: 0, alpha: 0.22 * alpha).cgColor
    )
  }

  private func neutralInk(alpha: CGFloat, highlighted: Bool = false) -> CGColor {
    if highlighted {
      return NSColor(red: 0.62, green: 0.65, blue: 0.70, alpha: alpha).cgColor
    }
    return NSColor(red: 0.545, green: 0.573, blue: 0.624, alpha: alpha).cgColor
  }

  private func setupInk(highlighted: Bool, pressed: Bool) -> CGColor {
    let alpha: CGFloat = pressed ? 0.70 : 1.0
    if highlighted {
      return NSColor(red: 0.91, green: 0.61, blue: 0.23, alpha: alpha).cgColor
    }
    return NSColor(red: 0.86, green: 0.56, blue: 0.19, alpha: alpha).cgColor
  }

  private func errorInk(highlighted: Bool, pressed: Bool) -> CGColor {
    let alpha: CGFloat = pressed ? 0.70 : 1.0
    if highlighted {
      return NSColor(red: 0.93, green: 0.39, blue: 0.37, alpha: alpha).cgColor
    }
    return NSColor(red: 0.88, green: 0.35, blue: 0.33, alpha: alpha).cgColor
  }

  private func fillDot(
    x: CGFloat, y: CGFloat, r: CGFloat, color: CGColor, shadowAlpha: CGFloat, ctx: CGContext
  ) {
    ctx.saveGState()
    applyContactShadow(ctx, alpha: shadowAlpha)
    ctx.setFillColor(color)
    ctx.fillEllipse(in: CGRect(x: x - r, y: y - r, width: r * 2, height: r * 2))
    ctx.restoreGState()
  }

  private func fillPill(
    rect: CGRect, color: CGColor, shadowAlpha: CGFloat, ctx: CGContext
  ) {
    ctx.saveGState()
    applyContactShadow(ctx, alpha: shadowAlpha)
    ctx.setFillColor(color)
    ctx.addPath(
      CGPath(
        roundedRect: rect, cornerWidth: rect.height * 0.5, cornerHeight: rect.height * 0.5,
        transform: nil))
    ctx.fillPath()
    ctx.restoreGState()
  }

  private func strokeGlyph(
    lineWidth: CGFloat,
    color: CGColor,
    shadowAlpha: CGFloat,
    ctx: CGContext,
    build: (CGContext) -> Void
  ) {
    ctx.saveGState()
    applyContactShadow(ctx, alpha: shadowAlpha)
    ctx.setLineCap(.round)
    ctx.setLineJoin(.round)
    ctx.setStrokeColor(color)
    ctx.setLineWidth(lineWidth)
    build(ctx)
    ctx.strokePath()
    ctx.restoreGState()
  }

  // MARK: - Listening: PTT (`• • •`) & Hands-Free (`▬ · ·`)
  private func drawListening(
    state: CapsuleVisualState,
    cx: CGFloat,
    cy: CGFloat,
    time: TimeInterval,
    reduced: Bool,
    ctx: CGContext
  ) {
    let clamped = min(1.0, max(0.0, state.level))
    let env = pow(clamped, 0.78)

    if state.handsFree {
      // Left slot: steady matte warm-amber lock capsule (`▬`), zero hard outline
      let pillW: CGFloat = 7.8
      let pillH: CGFloat = 3.7
      let pillRect = CGRect(x: cx - 13.8, y: cy - pillH * 0.5, width: pillW, height: pillH)
      fillPill(
        rect: pillRect,
        color: setupInk(highlighted: false, pressed: false),
        shadowAlpha: 1.0,
        ctx: ctx
      )

      // Right 2 slots: solid voice-reactive matte neutral dots
      let offsets: [CGFloat] = [1.5, 10.5]
      for (idx, dx) in offsets.enumerated() {
        let wave = reduced ? 0.0 : sin(time * 4.8 + Double(idx + 1) * 1.4)
        let r = CGFloat(2.05 + env * (1.05 + 0.35 * wave))
        let alpha = CGFloat(0.86 + env * 0.14)
        fillDot(
          x: cx + dx, y: cy, r: r, color: neutralInk(alpha: alpha), shadowAlpha: alpha, ctx: ctx)
      }
      return
    }

    // PTT: 3 symmetric matte micro-dots (`• • •`), center leads, flanks gently trail
    let positions: [(CGFloat, Double, Double)] = [
      (-9.5, 0.72, 0.0),
      (0.0, 1.00, 0.9),
      (9.5, 0.72, 1.8),
    ]
    for (dx, weight, phaseOffset) in positions {
      let wave = reduced ? 0.0 : sin(time * 5.0 - phaseOffset)
      let r = CGFloat(2.05 + env * weight * (1.20 + 0.38 * wave))
      let alpha = CGFloat(0.84 + env * weight * 0.16)
      fillDot(
        x: cx + dx, y: cy, r: r, color: neutralInk(alpha: alpha), shadowAlpha: alpha, ctx: ctx)
    }
  }

  // MARK: - Finalizing / Delivering: Quiet Sequential Opacity Relay (`· • ·`)
  private func drawFinalizing(
    cx: CGFloat, cy: CGFloat, time: TimeInterval, reduced: Bool, ctx: CGContext
  ) {
    let spacing: CGFloat = 8.8
    let r: CGFloat = 1.9
    for idx in 0..<3 {
      let dx = CGFloat(idx - 1) * spacing
      let phase = reduced ? 0.5 : (sin(time * 4.0 - Double(idx) * 1.05) + 1.0) * 0.5
      let alpha = CGFloat(0.42 + phase * 0.58)
      fillDot(
        x: cx + dx, y: cy, r: r, color: neutralInk(alpha: alpha), shadowAlpha: alpha, ctx: ctx)
    }
  }

  // MARK: - AwaitingCopy (4B Dot-Grammar Native): Left Captured Dot (Hover -> `×`) + Right Copy Glyph
  private func drawAwaitingCopy(
    cx: CGFloat,
    cy: CGFloat,
    elapsed: TimeInterval,
    reduced: Bool,
    ctx: CGContext
  ) {
    let reveal: CGFloat = reduced ? 1.0 : CGFloat(easeOutCubic(min(1.0, elapsed / 0.14)))
    let leftX = cx - 9.5
    let rightX = cx + 8.5

    ctx.saveGState()
    ctx.setAlpha(reveal)

    // Left slot: calm captured-state dot; hover cleanly morphs into muted coral `×`
    if hoverZone == .dismiss {
      let col = errorInk(highlighted: true, pressed: pressedZone == .dismiss)
      drawCrossGlyph(
        center: CGPoint(x: leftX, y: cy),
        radius: 2.75,
        color: col,
        lineWidth: 1.52,
        shadowAlpha: pressedZone == .dismiss ? 0.70 : 1.0,
        ctx: ctx
      )
    } else {
      let dotAlpha: CGFloat = pressedZone == .dismiss ? 0.56 : 0.88
      fillDot(
        x: leftX, y: cy, r: 2.2, color: neutralInk(alpha: dotAlpha), shadowAlpha: dotAlpha, ctx: ctx)
    }

    // Right slot: crisp double-sheet copy glyph (pure stroke & luminance lift on hover)
    let copyAlpha: CGFloat
    let copyLineWidth: CGFloat
    let copyHighlighted: Bool
    if pressedZone == .copy {
      copyAlpha = 0.68
      copyLineWidth = 1.38
      copyHighlighted = false
    } else if hoverZone == .copy {
      copyAlpha = 1.0
      copyLineWidth = 1.56
      copyHighlighted = true
    } else {
      copyAlpha = 0.96
      copyLineWidth = 1.42
      copyHighlighted = false
    }
    drawCopyGlyph(
      center: CGPoint(x: rightX, y: cy),
      scale: 0.88,
      color: neutralInk(alpha: copyAlpha, highlighted: copyHighlighted),
      lineWidth: copyLineWidth,
      shadowAlpha: copyAlpha,
      ctx: ctx
    )

    ctx.restoreGState()
  }

  // MARK: - Completion: Crisp Matte Checkmark (`✓`)
  private func drawCompletion(
    cx: CGFloat,
    cy: CGFloat,
    elapsed: TimeInterval,
    reduced: Bool,
    ctx: CGContext
  ) {
    let p: CGFloat = reduced ? 1.0 : CGFloat(easeOutCubic(min(1.0, elapsed / 0.16)))
    let s: CGFloat = 0.94
    // Non-flipped AppKit coordinates (+Y is UP)
    let p0 = CGPoint(x: cx - 4.0 * s, y: cy - 0.2 * s)
    let p1 = CGPoint(x: cx - 1.0 * s, y: cy - 3.2 * s)
    let p2 = CGPoint(x: cx + 4.4 * s, y: cy + 2.8 * s)
    let alpha = min(1.0, p * 1.4)

    strokeGlyph(
      lineWidth: 1.68,
      color: neutralInk(alpha: alpha),
      shadowAlpha: alpha,
      ctx: ctx
    ) { c in
      c.beginPath()
      c.move(to: p0)
      if p <= 0.42 {
        let u = p / 0.42
        c.addLine(to: CGPoint(x: lerp(p0.x, p1.x, u), y: lerp(p0.y, p1.y, u)))
      } else {
        let u = (p - 0.42) / 0.58
        c.addLine(to: p1)
        c.addLine(to: CGPoint(x: lerp(p1.x, p2.x, u), y: lerp(p1.y, p2.y, u)))
      }
    }
  }

  // MARK: - Empty Speech Settle: Calm Neutral Dash (`—`)
  private func drawEmpty(
    cx: CGFloat,
    cy: CGFloat,
    elapsed: TimeInterval,
    reduced: Bool,
    ctx: CGContext
  ) {
    let p: CGFloat = reduced ? 1.0 : CGFloat(easeOutCubic(min(1.0, elapsed / 0.14)))
    let halfW = lerp(8.5, 6.2, p)
    strokeGlyph(
      lineWidth: 1.55,
      color: neutralInk(alpha: 0.90),
      shadowAlpha: 0.90,
      ctx: ctx
    ) { c in
      c.beginPath()
      c.move(to: CGPoint(x: cx - halfW, y: cy))
      c.addLine(to: CGPoint(x: cx + halfW, y: cy))
    }
  }

  // MARK: - Notice (4B Dot-Grammar Native): Setup (`○ ○ ○`) & Runtime Error (`· / ·`)
  private func drawNotice(
    signal: NoticeSignal, cx: CGFloat, cy: CGFloat, ctx: CGContext
  ) {
    if signal.isSetupRequired {
      let col = setupInk(highlighted: hoverNotice, pressed: pressedNotice)
      let spacing: CGFloat = 9.0
      let r: CGFloat = 2.25
      strokeGlyph(
        lineWidth: hoverNotice ? 1.56 : 1.42,
        color: col,
        shadowAlpha: pressedNotice ? 0.70 : 1.0,
        ctx: ctx
      ) { c in
        c.beginPath()
        for idx in -1...1 {
          let dx = CGFloat(idx) * spacing
          c.addEllipse(in: CGRect(x: cx + dx - r, y: cy - r, width: r * 2, height: r * 2))
        }
      }
    } else {
      let spacing: CGFloat = 9.0
      let dotR: CGFloat = 1.75
      let dotAlpha: CGFloat = hoverNotice ? 0.92 : 0.80
      fillDot(
        x: cx - spacing, y: cy, r: dotR, color: neutralInk(alpha: dotAlpha), shadowAlpha: dotAlpha,
        ctx: ctx)
      fillDot(
        x: cx + spacing, y: cy, r: dotR, color: neutralInk(alpha: dotAlpha), shadowAlpha: dotAlpha,
        ctx: ctx)

      // Centered calm coral break slash (`· / ·`), non-flipped +Y is UP
      let slashCol = errorInk(highlighted: hoverNotice, pressed: pressedNotice)
      strokeGlyph(
        lineWidth: hoverNotice ? 1.76 : 1.62,
        color: slashCol,
        shadowAlpha: pressedNotice ? 0.70 : 1.0,
        ctx: ctx
      ) { c in
        c.beginPath()
        c.move(to: CGPoint(x: cx - 2.3, y: cy - 3.0))
        c.addLine(to: CGPoint(x: cx + 2.3, y: cy + 3.0))
      }
    }
  }

  // MARK: - Crisp Micro Vector Primitives (Non-Flipped AppKit Coordinates: +Y is UP)
  private func drawCrossGlyph(
    center: CGPoint,
    radius r: CGFloat,
    color: CGColor,
    lineWidth: CGFloat,
    shadowAlpha: CGFloat,
    ctx: CGContext
  ) {
    strokeGlyph(lineWidth: lineWidth, color: color, shadowAlpha: shadowAlpha, ctx: ctx) { c in
      c.beginPath()
      c.move(to: CGPoint(x: center.x - r, y: center.y - r))
      c.addLine(to: CGPoint(x: center.x + r, y: center.y + r))
      c.move(to: CGPoint(x: center.x + r, y: center.y - r))
      c.addLine(to: CGPoint(x: center.x - r, y: center.y + r))
    }
  }

  private func drawCopyGlyph(
    center: CGPoint,
    scale s: CGFloat,
    color: CGColor,
    lineWidth: CGFloat,
    shadowAlpha: CGFloat,
    ctx: CGContext
  ) {
    strokeGlyph(lineWidth: lineWidth, color: color, shadowAlpha: shadowAlpha, ctx: ctx) { c in
      c.beginPath()
      c.move(to: CGPoint(x: center.x + 1.6 * s, y: center.y + 3.2 * s))
      c.addQuadCurve(
        to: CGPoint(x: center.x + 0.4 * s, y: center.y + 4.4 * s),
        control: CGPoint(x: center.x + 1.6 * s, y: center.y + 4.4 * s)
      )
      c.addLine(to: CGPoint(x: center.x - 3.3 * s, y: center.y + 4.4 * s))
      c.addQuadCurve(
        to: CGPoint(x: center.x - 4.6 * s, y: center.y + 3.1 * s),
        control: CGPoint(x: center.x - 4.6 * s, y: center.y + 4.4 * s)
      )
      c.addLine(to: CGPoint(x: center.x - 4.6 * s, y: center.y - 1.3 * s))
      c.addQuadCurve(
        to: CGPoint(x: center.x - 3.3 * s, y: center.y - 2.6 * s),
        control: CGPoint(x: center.x - 4.6 * s, y: center.y - 2.6 * s)
      )
      c.addLine(to: CGPoint(x: center.x - 2.9 * s, y: center.y - 2.6 * s))

      let frontRect = CGRect(
        x: center.x - 1.6 * s,
        y: center.y - 4.8 * s,
        width: 6.2 * s,
        height: 6.8 * s
      )
      let frontPath = CGPath(
        roundedRect: frontRect, cornerWidth: 1.5 * s, cornerHeight: 1.5 * s, transform: nil)
      c.addPath(frontPath)
    }
  }

  private func easeOutCubic(_ t: Double) -> Double {
    let x = max(0.0, min(1.0, t))
    return 1.0 - pow(1.0 - x, 3.0)
  }

  private func lerp(_ a: CGFloat, _ b: CGFloat, _ t: CGFloat) -> CGFloat {
    a + (b - a) * t
  }
}
