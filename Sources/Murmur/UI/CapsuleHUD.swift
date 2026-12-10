import AppKit

struct CapsuleVisualState: Equatable, Sendable {
  var phase: DictationPhase = .idle
  var handsFree: Bool = false
  var clipboardRoute: Bool = false
  var level: Double = 0

  /// Stage Monitor (Plan 4): dual-layer frosted smoked glass with a recessed obsidian acoustic
  /// viewfinder (108 × 36 pt, 3.00:1 proportion) — effortlessly legible on pitch-dark IDEs while
  /// never hijacking center vision.
  var pillSize: CGSize {
    let height: CGFloat = 36
    switch phase {
    case .finalizing, .delivering:
      return CGSize(width: clipboardRoute ? 110 : 92, height: height)

    case .feedback:
      return CGSize(width: clipboardRoute ? 100 : 84, height: height)

    case .empty:
      return CGSize(width: 80, height: height)

    case .notice:
      return CGSize(width: 88, height: height)

    default:
      return CGSize(width: clipboardRoute ? 126 : 108, height: height)
    }
  }
}

@MainActor
final class CapsulePanel: NSPanel {
  static let shadowMargin: CGFloat = 24
  static let defaultBottomInset: CGFloat = 34

  var onClickNotice: (() -> Void)?
  private var presentation = 0
  private let capsuleView = OpticalCapsuleView()

  override var canBecomeKey: Bool { false }
  override var canBecomeMain: Bool { false }

  init() {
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
    isMovableByWindowBackground = true
    collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .stationary]
    appearance = NSAppearance(named: .darkAqua)

    capsuleView.frame = NSRect(origin: .zero, size: frameSize)
    capsuleView.autoresizingMask = [.width, .height]
    capsuleView.onClickNotice = { [weak self] in self?.onClickNotice?() }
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

  func present() {
    guard let screen = targetScreen() else { return }
    let area = screen.visibleFrame
    if !isVisible {
      let dx = UserDefaults.standard.double(forKey: "hudX")
      let dy = UserDefaults.standard.double(forKey: "hudY")
      let origin = clampedOrigin(
        x: area.midX - frame.width / 2 + dx,
        y: area.minY + Self.defaultBottomInset - Self.shadowMargin + dy,
        size: frame.size,
        in: area
      )
      setFrameOrigin(origin)
    }
    presentation += 1
    let reduced = NSWorkspace.shared.accessibilityDisplayShouldReduceMotion
    if !isVisible && !reduced {
      alphaValue = 0
      orderFrontRegardless()
      NSAnimationContext.runAnimationGroup { ctx in
        ctx.duration = 0.14
        ctx.timingFunction = CAMediaTimingFunction(name: .easeOut)
        animator().alphaValue = 1
      }
    } else {
      alphaValue = 1
      orderFrontRegardless()
    }
    capsuleView.startAnimatingIfNeeded()
  }

  func hideImmediately() {
    presentation += 1
    capsuleView.stopAnimating()
    orderOut(nil)
    alphaValue = 1
  }

  func dismiss(after delay: TimeInterval, duration: TimeInterval) {
    let token = presentation
    DispatchQueue.main.asyncAfter(deadline: .now() + delay) { [weak self] in
      guard let self, self.presentation == token else { return }
      let dur = NSWorkspace.shared.accessibilityDisplayShouldReduceMotion ? 0 : duration
      NSAnimationContext.runAnimationGroup { ctx in
        ctx.duration = dur
        ctx.timingFunction = CAMediaTimingFunction(name: .easeIn)
        self.animator().alphaValue = 0
      }
    }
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
        ctx.duration = 0.22
        ctx.timingFunction = CAMediaTimingFunction(name: .easeOut)
        animator().setFrameOrigin(origin)
      }
    } else {
      setFrameOrigin(origin)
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
    let target = NSRect(origin: origin, size: size)
    if isVisible && !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion {
      NSAnimationContext.runAnimationGroup { ctx in
        ctx.duration = 0.18
        ctx.timingFunction = CAMediaTimingFunction(controlPoints: 0.22, 1.0, 0.36, 1.0)
        animator().setFrame(target, display: true)
      }
    } else {
      setFrame(target, display: true)
    }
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

  override func sendEvent(_ event: NSEvent) {
    super.sendEvent(event)
    if event.type == .leftMouseUp, let area = (screen ?? targetScreen())?.visibleFrame {
      UserDefaults.standard.set(frame.midX - area.midX, forKey: "hudX")
      UserDefaults.standard.set(
        frame.minY - (area.minY + Self.defaultBottomInset - Self.shadowMargin), forKey: "hudY")
    }
  }
}

// MARK: - Stage Monitor View (Plan 4: 108×36pt Dual-Layer Smoked Glass + Recessed Obsidian Viewfinder)
@MainActor
final class OpticalCapsuleView: NSView {
  var onClickNotice: (() -> Void)?

  var state = CapsuleVisualState() {
    didSet {
      let phaseChanged = oldValue.phase != state.phase
      if phaseChanged {
        canvasView.phaseEnteredAt = Date.timeIntervalSinceReferenceDate
        if state.phase != .listening {
          displayLevel = 0
        }
      }
      if phaseChanged || oldValue.handsFree != state.handsFree
        || oldValue.clipboardRoute != state.clipboardRoute
      {
        startAnimatingIfNeeded()
        outerHaloView.needsDisplay = true
        canvasView.needsDisplay = true
      }
    }
  }

  private var displayLevel: Double = 0
  private let shadowLayer = CALayer()
  private let outerHaloView = OuterAmbientLiftView()
  private let visualEffect = NSVisualEffectView()
  private let canvasView = StageMonitorCanvasView()
  private var displayTimer: Timer?
  private var mouseDownLocation: NSPoint?

  override init(frame frameRect: NSRect) {
    super.init(frame: frameRect)
    wantsLayer = true
    appearance = NSAppearance(named: .darkAqua)
    layer?.masksToBounds = false

    // Grounded ambient depth shadow beneath outer frosted housing
    shadowLayer.backgroundColor = NSColor(white: 0.04, alpha: 0.40).cgColor
    shadowLayer.shadowColor = NSColor.black.cgColor
    shadowLayer.shadowOpacity = 0.58
    shadowLayer.shadowRadius = 16
    shadowLayer.shadowOffset = CGSize(width: 0, height: -6)
    layer?.addSublayer(shadowLayer)

    // Subtle diffused outer presence lift strictly outside pill perimeter
    outerHaloView.wantsLayer = true
    outerHaloView.providerState = { [weak self] in self?.effectiveState() ?? CapsuleVisualState() }
    addSubview(outerHaloView)

    // Native behind-window smoked frosted glass outer housing
    visualEffect.material = .hudWindow
    visualEffect.blendingMode = .behindWindow
    visualEffect.state = .active
    visualEffect.appearance = NSAppearance(named: .darkAqua)
    visualEffect.wantsLayer = true
    visualEffect.layer?.masksToBounds = true
    addSubview(visualEffect)

    // Precision 60fps Stage Monitor viewfinder & dual-string renderer
    canvasView.wantsLayer = true
    canvasView.providerState = { [weak self] in self?.effectiveState() ?? CapsuleVisualState() }
    visualEffect.addSubview(canvasView)
  }

  required init?(coder: NSCoder) { nil }

  private func effectiveState() -> CapsuleVisualState {
    var copy = state
    copy.level = canvasView.fixedTime != nil ? state.level : displayLevel
    return copy
  }

  override func layout() {
    super.layout()
    let m = CapsulePanel.shadowMargin
    let pillRect = bounds.insetBy(dx: m, dy: m)
    let radius = pillRect.height / 2

    CATransaction.begin()
    CATransaction.setDisableActions(true)
    shadowLayer.frame = pillRect
    shadowLayer.cornerRadius = radius
    shadowLayer.shadowPath = CGPath(
      roundedRect: CGRect(origin: .zero, size: pillRect.size),
      cornerWidth: radius,
      cornerHeight: radius,
      transform: nil
    )
    CATransaction.commit()

    outerHaloView.frame = bounds
    outerHaloView.pillRect = pillRect
    outerHaloView.needsDisplay = true

    visualEffect.frame = pillRect
    visualEffect.layer?.cornerRadius = radius
    canvasView.frame = visualEffect.bounds
    canvasView.needsDisplay = true
  }

  func updateLevel(_ level: Double) {
    state.level = level
  }

  func startAnimatingIfNeeded() {
    let shouldAnimate: Bool
    switch state.phase {
    case .listening, .finalizing, .delivering, .feedback, .empty, .notice:
      shouldAnimate = !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion
    case .idle:
      shouldAnimate = false
    }

    if shouldAnimate {
      guard displayTimer == nil else { return }
      let timer = Timer(timeInterval: 1.0 / 60.0, repeats: true) { [weak self] _ in
        Task { @MainActor [weak self] in
          self?.tickFrame()
        }
      }
      displayTimer = timer
      RunLoop.main.add(timer, forMode: .common)
    } else {
      stopAnimating()
      displayLevel = state.level
      outerHaloView.needsDisplay = true
      canvasView.needsDisplay = true
    }
  }

  private func tickFrame() {
    let target = state.phase == .listening ? state.level : 0
    let alpha = target > displayLevel ? 0.36 : 0.16
    displayLevel += (target - displayLevel) * alpha
    outerHaloView.needsDisplay = true
    canvasView.needsDisplay = true
  }

  func stopAnimating() {
    displayTimer?.invalidate()
    displayTimer = nil
  }

  override func mouseDown(with event: NSEvent) {
    mouseDownLocation = event.locationInWindow
    super.mouseDown(with: event)
  }

  override func mouseUp(with event: NSEvent) {
    super.mouseUp(with: event)
    guard let start = mouseDownLocation else { return }
    mouseDownLocation = nil
    let dx = abs(event.locationInWindow.x - start.x)
    let dy = abs(event.locationInWindow.y - start.y)
    if dx < 4 && dy < 4 {
      onClickNotice?()
    }
  }

  /// Renders a deterministic Retina snapshot for automated visual verification tests.
  func renderSnapshot(
    state: CapsuleVisualState,
    time: TimeInterval = 0.85,
    phaseElapsed: TimeInterval = 0.28
  ) -> NSBitmapImageRep? {
    self.state = state
    self.displayLevel = state.level
    let pill = state.pillSize
    let pad = CapsulePanel.shadowMargin
    let total = CGSize(width: pill.width + pad * 2, height: pill.height + pad * 2)
    frame = NSRect(origin: .zero, size: total)
    outerHaloView.fixedTime = time
    canvasView.fixedTime = time
    canvasView.phaseEnteredAt = time - phaseElapsed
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
    outerHaloView.fixedTime = nil
    canvasView.fixedTime = nil
    return rep
  }
}

// MARK: - Subtle Outer Ambient Lift (Strictly Outside Pill Perimeter)
@MainActor
private final class OuterAmbientLiftView: NSView {
  var providerState: () -> CapsuleVisualState = { CapsuleVisualState() }
  var pillRect: NSRect = .zero
  var fixedTime: TimeInterval?

  override var isFlipped: Bool { false }

  override func draw(_ dirtyRect: NSRect) {
    guard let ctx = NSGraphicsContext.current?.cgContext, pillRect.width > 0 else { return }
    let state = providerState()
    switch state.phase {
    case .idle, .feedback, .empty:
      return
    default:
      break
    }

    let clamped = min(1.0, max(0.0, state.level))
    let env = state.phase == .listening ? max(0.08, pow(clamped, 0.80)) : 0.12

    let haloColor: NSColor
    if case .notice(let signal) = state.phase {
      haloColor =
        signal.isSetupRequired
        ? NSColor(red: 0.85, green: 0.70, blue: 0.46, alpha: 0.24)
        : NSColor(red: 0.82, green: 0.49, blue: 0.45, alpha: 0.28)
    } else if state.handsFree {
      haloColor = NSColor(red: 0.82, green: 0.50, blue: 0.46, alpha: 0.15 + env * 0.13)
    } else {
      haloColor = NSColor(red: 0.92, green: 0.95, blue: 1.0, alpha: 0.11 + env * 0.11)
    }

    ctx.saveGState()
    let pillPath = CGPath(
      roundedRect: pillRect,
      cornerWidth: pillRect.height / 2,
      cornerHeight: pillRect.height / 2,
      transform: nil
    )
    ctx.addRect(bounds)
    ctx.addPath(pillPath)
    ctx.clip(using: .evenOdd)
    ctx.setShadow(offset: .zero, blur: 14, color: haloColor.cgColor)
    ctx.setFillColor(NSColor.black.cgColor)
    ctx.addPath(pillPath)
    ctx.fillPath()
    ctx.restoreGState()
  }
}

// MARK: - Plan 4 Stage Monitor Canvas (Outer Frosted Bezel + Recessed Obsidian Viewfinder)
@MainActor
private final class StageMonitorCanvasView: NSView {
  var providerState: () -> CapsuleVisualState = { CapsuleVisualState() }
  var fixedTime: TimeInterval?
  var phaseEnteredAt: TimeInterval = Date.timeIntervalSinceReferenceDate

  override var isFlipped: Bool { false }

  override func draw(_ dirtyRect: NSRect) {
    guard let ctx = NSGraphicsContext.current?.cgContext else { return }
    let rect = bounds
    let outerRadius = rect.height / 2
    let state = providerState()
    let t = fixedTime ?? Date.timeIntervalSinceReferenceDate
    let elapsed = max(0, t - phaseEnteredAt)

    // 1. Outer airy frosted smoked-glass housing
    ctx.saveGState()
    let outerPath = CGPath(
      roundedRect: rect, cornerWidth: outerRadius, cornerHeight: outerRadius, transform: nil)
    ctx.addPath(outerPath)
    ctx.clip()

    let outerColors = [
      NSColor(red: 0.267, green: 0.290, blue: 0.345, alpha: 0.56).cgColor,
      NSColor(red: 0.149, green: 0.165, blue: 0.204, alpha: 0.68).cgColor,
    ]
    if let outerGrad = CGGradient(
      colorsSpace: CGColorSpaceCreateDeviceRGB(), colors: outerColors as CFArray, locations: [0, 1])
    {
      ctx.drawLinearGradient(
        outerGrad,
        start: CGPoint(x: rect.midX, y: rect.maxY),
        end: CGPoint(x: rect.midX, y: rect.minY),
        options: []
      )
    }

    // Airy top optical meniscus refraction sheen across outer smoked-silver bezel
    let sheenH = rect.height * 0.52
    let sheenRect = CGRect(x: rect.minX, y: rect.maxY - sheenH, width: rect.width, height: sheenH)
    let sheenColors = [
      NSColor(white: 1.0, alpha: 0.18).cgColor,
      NSColor(white: 1.0, alpha: 0.0).cgColor,
    ]
    if let sheenGrad = CGGradient(
      colorsSpace: CGColorSpaceCreateDeviceRGB(), colors: sheenColors as CFArray, locations: [0, 1])
    {
      ctx.drawLinearGradient(
        sheenGrad,
        start: CGPoint(x: rect.midX, y: sheenRect.maxY),
        end: CGPoint(x: rect.midX, y: sheenRect.minY),
        options: []
      )
    }
    ctx.restoreGState()

    // 2. Crisp 1.0pt outer specular bezel rim
    drawOuterRim(state: state, in: rect, radius: outerRadius, ctx: ctx)

    // 3. Recessed inner dark obsidian acoustic viewfinder stage (strong separation on dark IDEs)
    let inset: CGFloat = 3.5
    let innerRect = rect.insetBy(dx: inset, dy: inset)
    let innerRadius = innerRect.height / 2
    let innerPath = CGPath(
      roundedRect: innerRect, cornerWidth: innerRadius, cornerHeight: innerRadius, transform: nil)

    ctx.saveGState()
    ctx.addPath(innerPath)
    ctx.clip()

    let stageColors = [
      NSColor(red: 0.051, green: 0.059, blue: 0.075, alpha: 0.90).cgColor,
      NSColor(red: 0.075, green: 0.086, blue: 0.110, alpha: 0.86).cgColor,
    ]
    if let stageGrad = CGGradient(
      colorsSpace: CGColorSpaceCreateDeviceRGB(), colors: stageColors as CFArray, locations: [0, 1])
    {
      ctx.drawLinearGradient(
        stageGrad,
        start: CGPoint(x: innerRect.midX, y: innerRect.maxY),
        end: CGPoint(x: innerRect.midX, y: innerRect.minY),
        options: []
      )
    }

    // 4. Phase-specific precision vector rendering inside recessed viewfinder (strictly zero text)
    switch state.phase {
    case .notice(let signal):
      drawNoticeStage(signal: signal, in: innerRect, elapsed: elapsed, ctx: ctx)
    case .empty:
      drawEmptySettle(in: innerRect, elapsed: elapsed, ctx: ctx)
    case .finalizing, .delivering:
      drawFinalizingPulse(state: state, in: innerRect, time: t, ctx: ctx)
    case .feedback:
      drawAchromaticCompletion(state: state, in: innerRect, elapsed: elapsed, ctx: ctx)
    default:
      drawStageListening(state: state, in: innerRect, time: t, ctx: ctx)
    }

    ctx.restoreGState()

    // 5. Precision recessed inner bevel catchlight (subtle top recess shadow, crisp lower catchlight)
    drawInnerBevel(in: innerRect, radius: innerRadius, ctx: ctx)
  }

  private func drawOuterRim(
    state: CapsuleVisualState, in rect: NSRect, radius: CGFloat, ctx: CGContext
  ) {
    let insetRect = rect.insetBy(dx: 0.5, dy: 0.5)
    let r = max(0, radius - 0.5)
    let strokePath = CGPath(roundedRect: insetRect, cornerWidth: r, cornerHeight: r, transform: nil)

    ctx.saveGState()
    ctx.addPath(strokePath)
    ctx.setLineWidth(1.0)
    ctx.replacePathWithStrokedPath()
    ctx.clip()

    let topColor: NSColor
    if case .notice(let signal) = state.phase {
      topColor =
        signal.isSetupRequired
        ? NSColor(red: 0.90, green: 0.78, blue: 0.58, alpha: 0.56)
        : NSColor(red: 0.89, green: 0.62, blue: 0.58, alpha: 0.54)
    } else if state.handsFree && state.phase == .listening {
      topColor = NSColor(red: 0.94, green: 0.74, blue: 0.71, alpha: 0.56)
    } else {
      topColor = NSColor(white: 1.0, alpha: 0.52)
    }

    let rimColors = [
      topColor.cgColor,
      NSColor(red: 0.92, green: 0.94, blue: 0.98, alpha: 0.18).cgColor,
      NSColor(white: 1.0, alpha: 0.24).cgColor,
    ]
    if let rimGrad = CGGradient(
      colorsSpace: CGColorSpaceCreateDeviceRGB(),
      colors: rimColors as CFArray,
      locations: [0.0, 0.50, 1.0]
    ) {
      ctx.drawLinearGradient(
        rimGrad,
        start: CGPoint(x: rect.midX, y: rect.maxY),
        end: CGPoint(x: rect.midX, y: rect.minY),
        options: []
      )
    }
    ctx.restoreGState()
  }

  private func drawInnerBevel(in rect: NSRect, radius: CGFloat, ctx: CGContext) {
    let strokeRect = rect.insetBy(dx: 0.375, dy: 0.375)
    let r = max(0, radius - 0.375)
    let path = CGPath(roundedRect: strokeRect, cornerWidth: r, cornerHeight: r, transform: nil)

    ctx.saveGState()
    ctx.addPath(path)
    ctx.setLineWidth(0.75)
    ctx.replacePathWithStrokedPath()
    ctx.clip()

    let bevelColors = [
      NSColor(white: 0.0, alpha: 0.38).cgColor,
      NSColor(white: 1.0, alpha: 0.08).cgColor,
      NSColor(white: 1.0, alpha: 0.17).cgColor,
    ]
    if let grad = CGGradient(
      colorsSpace: CGColorSpaceCreateDeviceRGB(),
      colors: bevelColors as CFArray,
      locations: [0.0, 0.48, 1.0]
    ) {
      ctx.drawLinearGradient(
        grad,
        start: CGPoint(x: rect.midX, y: rect.maxY),
        end: CGPoint(x: rect.midX, y: rect.minY),
        options: []
      )
    }
    ctx.restoreGState()
  }

  // MARK: - Plan 4 Listening Viewfinder (Resonance Glow + Left Badge + Reticle + Dual Strings)
  private func drawStageListening(
    state: CapsuleVisualState, in rect: NSRect, time: TimeInterval, ctx: CGContext
  ) {
    let midY = rect.midY
    let clamped = min(1.0, max(0.0, state.level))
    let idleBreath = 0.085 + 0.040 * sin(time * 2.1)
    let env = max(idleBreath, pow(clamped, 0.78))

    // Center voice-reactive smoked-silver resonance lift (warm terracotta tint when hands-free)
    let glowR = rect.width * 0.42
    let glowCenter = CGPoint(x: rect.midX, y: midY)
    let glowStart: NSColor =
      state.handsFree
      ? NSColor(red: 0.82, green: 0.53, blue: 0.49, alpha: 0.07 + env * 0.16)
      : NSColor(red: 0.91, green: 0.94, blue: 1.0, alpha: 0.06 + env * 0.16)
    let glowEnd = glowStart.withAlphaComponent(0)
    if let radial = CGGradient(
      colorsSpace: CGColorSpaceCreateDeviceRGB(),
      colors: [glowStart.cgColor, glowEnd.cgColor] as CFArray,
      locations: [0.0, 1.0]
    ) {
      ctx.drawRadialGradient(
        radial,
        startCenter: glowCenter,
        startRadius: 0,
        endCenter: glowCenter,
        endRadius: glowR,
        options: [.drawsBeforeStartLocation]
      )
    }

    // Left micro-status badge inside recessed stage
    let badgeX = rect.minX + 13.0
    if state.handsFree {
      let pulse = 0.65 + 0.35 * sin(time * 3.5)
      ctx.saveGState()
      ctx.setStrokeColor(
        NSColor(red: 0.82, green: 0.50, blue: 0.46, alpha: 0.42 + 0.25 * pulse).cgColor)
      ctx.setLineWidth(1.0)
      ctx.strokeEllipse(in: CGRect(x: badgeX - 4.4, y: midY - 4.4, width: 8.8, height: 8.8))

      ctx.setFillColor(
        NSColor(red: 0.85, green: 0.52, blue: 0.47, alpha: 0.80 + 0.20 * pulse).cgColor)
      ctx.fillEllipse(in: CGRect(x: badgeX - 2.0, y: midY - 2.0, width: 4.0, height: 4.0))
      ctx.restoreGState()
    } else {
      let pulse = 0.55 + 0.45 * sin(time * 3.0)
      ctx.saveGState()
      ctx.setFillColor(
        NSColor(red: 0.94, green: 0.96, blue: 0.99, alpha: 0.55 + 0.35 * pulse).cgColor)
      ctx.fillEllipse(in: CGRect(x: badgeX - 2.1, y: midY - 2.1, width: 4.2, height: 4.2))
      ctx.restoreGState()
    }

    let x0 = rect.minX + 24.0
    let rightPad: CGFloat = state.clipboardRoute ? 28.0 : 13.0
    let waveW = max(28.0, rect.width - 24.0 - rightPad)

    // Fine optical viewfinder reticle ticks
    ctx.saveGState()
    ctx.setStrokeColor(NSColor(white: 1.0, alpha: 0.09).cgColor)
    ctx.setLineWidth(0.75)
    var tx = x0 + 5.0
    while tx <= x0 + waveW - 5.0 {
      ctx.move(to: CGPoint(x: tx, y: midY - 1.8))
      ctx.addLine(to: CGPoint(x: tx, y: midY + 1.8))
      tx += 9.0
    }
    ctx.strokePath()
    ctx.restoreGState()

    // Dual smoked-silver phase-interference strings with translucent interference veil
    let maxAmp = 8.8
    let steps = 60
    var primary: [CGPoint] = []
    var secondary: [CGPoint] = []
    primary.reserveCapacity(steps + 1)
    secondary.reserveCapacity(steps + 1)

    for i in 0...steps {
      let u = Double(i) / Double(steps)
      let px = x0 + CGFloat(u) * waveW
      let dy1 = waveOffset(u: u, time: time, env: env, maxAmp: maxAmp, phaseShift: 0)
      let dy2 = waveOffset(
        u: u, time: time, env: env, maxAmp: maxAmp * 0.88, phaseShift: .pi * 0.82)
      primary.append(CGPoint(x: px, y: midY + CGFloat(dy1)))
      secondary.append(CGPoint(x: px, y: midY + CGFloat(dy2)))
    }

    ctx.saveGState()
    ctx.beginPath()
    for (idx, pt) in primary.enumerated() {
      if idx == 0 { ctx.move(to: pt) } else { ctx.addLine(to: pt) }
    }
    for pt in secondary.reversed() {
      ctx.addLine(to: pt)
    }
    ctx.closePath()
    ctx.setFillColor(
      NSColor(red: 0.91, green: 0.93, blue: 0.97, alpha: 0.09 + env * 0.10).cgColor)
    ctx.fillPath()
    ctx.restoreGState()

    strokePolyline(
      secondary,
      color: NSColor(red: 0.77, green: 0.80, blue: 0.86, alpha: 0.56),
      lineWidth: 1.25,
      ctx: ctx
    )
    strokePolyline(
      primary,
      color: NSColor(red: 0.97, green: 0.98, blue: 1.0, alpha: 0.96),
      lineWidth: 1.65,
      ctx: ctx
    )

    if state.clipboardRoute {
      drawMiniClipboard(
        center: CGPoint(x: rect.maxX - 14.5, y: midY),
        color: NSColor(red: 0.87, green: 0.89, blue: 0.94, alpha: 0.80),
        scale: 0.96,
        ctx: ctx
      )
    }
  }

  private func waveOffset(
    u: Double, time: TimeInterval, env: Double, maxAmp: Double, phaseShift: Double
  ) -> Double {
    let win = pow(sin(u * .pi), 1.45)
    let freq = 10.5
    let f1 = sin(u * freq - time * 9.6 + phaseShift)
    let f2 = sin(u * (freq * 1.75) + time * 6.4 - phaseShift * 1.2) * 0.36
    let amp = (1.6 + env * maxAmp) * win
    return (f1 * 0.70 + f2 * 0.30) * amp
  }

  private func strokePolyline(
    _ points: [CGPoint], color: NSColor, lineWidth: CGFloat, ctx: CGContext
  ) {
    guard let first = points.first else { return }
    ctx.saveGState()
    ctx.beginPath()
    ctx.move(to: first)
    for pt in points.dropFirst() {
      ctx.addLine(to: pt)
    }
    ctx.setStrokeColor(color.cgColor)
    ctx.setLineWidth(lineWidth)
    ctx.setLineCap(.round)
    ctx.setLineJoin(.round)
    ctx.strokePath()
    ctx.restoreGState()
  }

  // MARK: - Finalizing Phase-Locked Traveling Sine Packet
  private func drawFinalizingPulse(
    state: CapsuleVisualState, in rect: NSRect, time: TimeInterval, ctx: CGContext
  ) {
    let midY = rect.midY
    let leftPad: CGFloat = 14
    let rightPad: CGFloat = state.clipboardRoute ? 28 : 14
    let x0 = rect.minX + leftPad
    let cw = max(24, rect.width - leftPad - rightPad)

    if state.clipboardRoute {
      drawMiniClipboard(
        center: CGPoint(x: rect.maxX - 14.5, y: midY),
        color: NSColor(red: 0.87, green: 0.89, blue: 0.94, alpha: 0.80),
        scale: 0.96,
        ctx: ctx
      )
    }

    let steps = 56
    let centerU = (sin(time * 4.4) + 1.0) * 0.5
    ctx.saveGState()
    ctx.beginPath()
    for i in 0...steps {
      let u = Double(i) / Double(steps)
      let dist = (u - centerU) * 4.2
      let packetEnv = exp(-dist * dist)
      let dy = sin(u * 20.0 - time * 11.0) * 5.5 * packetEnv
      let pt = CGPoint(x: x0 + CGFloat(u) * cw, y: midY + CGFloat(dy))
      if i == 0 { ctx.move(to: pt) } else { ctx.addLine(to: pt) }
    }
    ctx.setStrokeColor(NSColor(red: 0.96, green: 0.97, blue: 0.99, alpha: 0.94).cgColor)
    ctx.setLineWidth(1.55)
    ctx.setLineCap(.round)
    ctx.setLineJoin(.round)
    ctx.strokePath()
    ctx.restoreGState()
  }

  // MARK: - A1 Pure Achromatic Completion Moment (Contracting Platinum Hairline + Bold Crisp ✓)
  private func drawAchromaticCompletion(
    state: CapsuleVisualState, in rect: NSRect, elapsed: TimeInterval, ctx: CGContext
  ) {
    let midY = rect.midY
    let p = min(1.0, max(0.0, elapsed / 0.34))
    let eased = 1.0 - pow(1.0 - p, 2.3)

    let checkCenterX = state.clipboardRoute ? rect.midX - 9.0 : rect.midX

    let lineProgress = min(1.0, p / 0.44)
    let lineEased = 1.0 - pow(1.0 - lineProgress, 2.2)
    let half = max(1.5, CGFloat(1.0 - lineEased) * (rect.width * 0.34))
    let lineAlpha = max(0.0, 0.94 * (1.0 - lineEased))
    if lineAlpha > 0.02 {
      ctx.saveGState()
      ctx.setStrokeColor(NSColor(red: 0.96, green: 0.97, blue: 0.99, alpha: lineAlpha).cgColor)
      ctx.setLineWidth(1.35)
      ctx.setLineCap(.round)
      ctx.move(to: CGPoint(x: rect.midX - half, y: midY))
      ctx.addLine(to: CGPoint(x: rect.midX + half, y: midY))
      ctx.strokePath()
      ctx.restoreGState()
    }

    if eased > 0.28 {
      let checkAlpha = min(1.0, (eased - 0.28) / 0.38)
      drawCheckmark(
        center: CGPoint(x: checkCenterX, y: midY),
        scale: 1.0,
        color: NSColor(red: 0.97, green: 0.98, blue: 1.0, alpha: checkAlpha * 0.96),
        ctx: ctx
      )

      if state.clipboardRoute {
        drawMiniClipboard(
          center: CGPoint(x: rect.midX + 11.0, y: midY),
          color: NSColor(red: 0.87, green: 0.89, blue: 0.94, alpha: checkAlpha * 0.80),
          scale: 0.96,
          ctx: ctx
        )
      }
    }
  }

  // MARK: - Calm Neutral Empty-Speech Settle (Zero Error, Cool Frosted-Silver —)
  private func drawEmptySettle(in rect: NSRect, elapsed: TimeInterval, ctx: CGContext) {
    let midY = rect.midY
    let p = min(1.0, max(0.0, elapsed / 0.26))
    let eased = 1.0 - pow(1.0 - p, 2.2)
    // Waveform settles smoothly into a calm neutral silver dash (communicates "nothing captured, app OK").
    let halfWidth = CGFloat(15.0 - 7.5 * eased)
    let alpha = 0.72 - 0.14 * eased

    ctx.saveGState()
    ctx.setStrokeColor(NSColor(red: 0.82, green: 0.85, blue: 0.91, alpha: alpha).cgColor)
    ctx.setLineWidth(1.6)
    ctx.setLineCap(.round)
    ctx.move(to: CGPoint(x: rect.midX - halfWidth, y: midY))
    ctx.addLine(to: CGPoint(x: rect.midX + halfWidth, y: midY))
    ctx.strokePath()
    ctx.restoreGState()
  }

  // MARK: - Setup Attention (`!` Muted Sand-Gold) vs Runtime Failure (`×` Muted Terracotta)
  private func drawNoticeStage(
    signal: NoticeSignal, in rect: NSRect, elapsed: TimeInterval, ctx: CGContext
  ) {
    let midY = rect.midY
    let pulse = 0.55 + 0.45 * sin(elapsed * 7.5)

    let accent: NSColor =
      signal.isSetupRequired
      ? NSColor(red: 0.86, green: 0.71, blue: 0.47, alpha: 0.78 + 0.20 * pulse)
      : NSColor(red: 0.83, green: 0.50, blue: 0.46, alpha: 0.78 + 0.20 * pulse)

    // Subtle localized center stage glow
    let glowCenter = CGPoint(x: rect.midX, y: midY)
    if let radial = CGGradient(
      colorsSpace: CGColorSpaceCreateDeviceRGB(),
      colors: [accent.withAlphaComponent(0.14).cgColor, accent.withAlphaComponent(0).cgColor]
        as CFArray,
      locations: [0.0, 1.0]
    ) {
      ctx.drawRadialGradient(
        radial,
        startCenter: glowCenter,
        startRadius: 0,
        endCenter: glowCenter,
        endRadius: rect.width * 0.40,
        options: [.drawsBeforeStartLocation]
      )
    }

    ctx.saveGState()
    ctx.setStrokeColor(accent.withAlphaComponent(0.32 + 0.18 * pulse).cgColor)
    ctx.setLineWidth(1.15)
    ctx.setLineCap(.round)
    ctx.move(to: CGPoint(x: rect.minX + 13, y: midY))
    ctx.addLine(to: CGPoint(x: rect.midX - 10, y: midY))
    ctx.move(to: CGPoint(x: rect.midX + 10, y: midY))
    ctx.addLine(to: CGPoint(x: rect.maxX - 13, y: midY))
    ctx.strokePath()

    if signal.isSetupRequired {
      // Crisp rounded `!` (missing API key / invalid config.json / missing microphone permission)
      ctx.setStrokeColor(accent.cgColor)
      ctx.setLineWidth(1.85)
      ctx.setLineCap(.round)
      ctx.move(to: CGPoint(x: rect.midX, y: midY + 4.4))
      ctx.addLine(to: CGPoint(x: rect.midX, y: midY - 0.7))
      ctx.strokePath()

      ctx.setFillColor(accent.cgColor)
      ctx.fillEllipse(in: CGRect(x: rect.midX - 1.1, y: midY - 4.7, width: 2.2, height: 2.2))
    } else {
      // Crisp `×` (genuine API / network / audio hardware failure)
      let r: CGFloat = 3.8
      ctx.setStrokeColor(accent.cgColor)
      ctx.setLineWidth(1.65)
      ctx.move(to: CGPoint(x: rect.midX - r, y: midY - r))
      ctx.addLine(to: CGPoint(x: rect.midX + r, y: midY + r))
      ctx.move(to: CGPoint(x: rect.midX + r, y: midY - r))
      ctx.addLine(to: CGPoint(x: rect.midX - r, y: midY + r))
      ctx.strokePath()
    }
    ctx.restoreGState()
  }

  // MARK: - Crisp CoreGraphics Vector Micro-Glyphs
  private func drawMiniClipboard(center: CGPoint, color: NSColor, scale: CGFloat, ctx: CGContext) {
    ctx.saveGState()
    ctx.setStrokeColor(color.cgColor)
    ctx.setLineWidth(1.15)
    let body = CGRect(
      x: center.x - 3.8 * scale,
      y: center.y - 4.6 * scale,
      width: 7.6 * scale,
      height: 9.2 * scale
    )
    let path = CGPath(
      roundedRect: body, cornerWidth: 1.6 * scale, cornerHeight: 1.6 * scale, transform: nil)
    ctx.addPath(path)
    ctx.strokePath()

    ctx.setFillColor(color.cgColor)
    ctx.fill(
      CGRect(
        x: center.x - 1.7 * scale,
        y: center.y + 3.9 * scale,
        width: 3.4 * scale,
        height: 1.5 * scale
      )
    )
    ctx.restoreGState()
  }

  private func drawCheckmark(center: CGPoint, scale: CGFloat, color: NSColor, ctx: CGContext) {
    ctx.saveGState()
    ctx.setStrokeColor(color.cgColor)
    ctx.setLineWidth(1.85)
    ctx.setLineCap(.round)
    ctx.setLineJoin(.round)
    ctx.move(to: CGPoint(x: center.x - 5.0 * scale, y: center.y - 0.3 * scale))
    ctx.addLine(to: CGPoint(x: center.x - 1.3 * scale, y: center.y - 4.1 * scale))
    ctx.addLine(to: CGPoint(x: center.x + 5.6 * scale, y: center.y + 3.8 * scale))
    ctx.strokePath()
    ctx.restoreGState()
  }
}
