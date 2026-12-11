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

  /// Plan B (Harmonic Veil) + Plan B-4 (Tethered Silk Gooey Split):
  /// Constant 42pt airy optical glass height across all states, zero left dot and zero trailing
  /// clipboard square during active capture/finalizing. When delivery cannot auto-paste,
  /// `.awaitingCopy` stretches the harmonic silk strands cleanly through an ease-in-out liquid
  /// bridge into an 84pt left silk chamber + 12pt luminous silk tether + 46pt optical copy bead
  /// (142pt total, centered inside a 148pt canvas).
  var pillSize: CGSize {
    let height: CGFloat = 42
    switch phase {
    case .finalizing, .delivering:
      return CGSize(width: 114, height: height)

    case .awaitingCopy:
      return CGSize(width: 148, height: height)

    case .feedback(let destination):
      return CGSize(width: destination == .clipboard ? 148 : 92, height: height)

    case .empty:
      return CGSize(width: 88, height: height)

    case .notice:
      return CGSize(width: 96, height: height)

    default:
      return CGSize(width: 126, height: height)
    }
  }
}

// MARK: - Plan B-4 Tethered Silk Analytic Kinematics (Ease-In-Out Gooey Button Split)
private struct SilkSplitGeometry {
  static let splitDuration: TimeInterval = 0.58
  static let reverseMergeDuration: TimeInterval = 0.34
  static let radius: CGFloat = 21.0
  static let leftRestWidth: CGFloat = 84.0
  static let rightRestWidth: CGFloat = 46.0
  static let restGap: CGFloat = 12.0
  static let snapGap: CGFloat = 7.0
  static let startUnifiedWidth: CGFloat = 114.0
  static let snapProgress: CGFloat = 0.68

  let aL: CGFloat
  let bL: CGFloat
  let aR: CGFloat
  let bR: CGFloat
  let isMerged: Bool
  let neckY: CGFloat
  let recoil: CGFloat
  let progress: CGFloat

  var leftCenterX: CGFloat { (aL + bL) * 0.5 }
  var rightCenterX: CGFloat { (aR + bR) * 0.5 }
  var leftWidth: CGFloat { (bL - aL) + Self.radius * 2 }
  var rightWidth: CGFloat { (bR - aR) + Self.radius * 2 }
  var leftRect: CGRect {
    CGRect(x: aL - Self.radius, y: -Self.radius, width: leftWidth, height: Self.radius * 2)
  }
  var rightRect: CGRect {
    CGRect(x: aR - Self.radius, y: -Self.radius, width: rightWidth, height: Self.radius * 2)
  }

  static func easeInOutCubic(_ t: CGFloat) -> CGFloat {
    let x = max(0, min(1, t))
    return x < 0.5 ? 4 * x * x * x : 1 - pow(-2 * x + 2, 3) / 2
  }

  static func lerp(_ a: CGFloat, _ b: CGFloat, _ t: CGFloat) -> CGFloat {
    a + (b - a) * t
  }

  /// Evaluates Plan B-4 Tethered Silk split geometry along smooth ease-in-out progression `easedProgress`
  /// in `[0, 1]` (0 = unified 114pt finalizing pill, 1 = settled 84 + 12 + 46 twin optical pods).
  static func evaluate(easedProgress rawP: CGFloat, isReverse: Bool = false) -> SilkSplitGeometry {
    let r = radius
    let p = max(0, min(1, rawP))

    // Resting twin pod spine coordinates centered around x = 0 (total 142pt, gap 12.0pt)
    let totalW = leftRestWidth + restGap + rightRestWidth
    let finalLeftMin = -totalW * 0.5
    let finalRightMax = totalW * 0.5
    let finalAL = finalLeftMin + r
    let finalBL = finalLeftMin + leftRestWidth - r
    let finalAR = finalRightMax - rightRestWidth + r
    let finalBR = finalRightMax - r

    // Pinch-off boundary spine coordinates (gap 7.0pt, D = 49.0pt > 2R so pods never overlap)
    let snapTotalW = leftRestWidth + snapGap + rightRestWidth
    let snapLeftMin = -snapTotalW * 0.5
    let snapRightMax = snapTotalW * 0.5
    let snapAL = snapLeftMin + r
    let snapBL = snapLeftMin + leftRestWidth - r
    let snapAR = snapRightMax - rightRestWidth + r
    let snapBR = snapRightMax - r

    // Starting unified 114pt finalizing capsule (smoothly fused at p = 0)
    let initAL = -startUnifiedWidth * 0.5 + r
    let initBR = startUnifiedWidth * 0.5 - r
    let seam = max(initAL + 4, min(initBR - 4, (snapBL + snapAR) * 0.5))
    let initBL = max(initAL, min(initBR - 10, seam - 9))
    let initAR = max(initAL + 10, min(initBR, seam + 9))

    if p < snapProgress {
      let u = p / snapProgress
      let aL = lerp(initAL, snapAL, u)
      let bL = lerp(initBL, snapBL, u)
      let aR = lerp(initAR, snapAR, u)
      let bR = lerp(initBR, snapBR, u)
      let neckY = lerp(r, 1.5, pow(u, 1.35))
      return SilkSplitGeometry(
        aL: aL,
        bL: bL,
        aR: aR,
        bR: bR,
        isMerged: true,
        neckY: neckY,
        recoil: 0,
        progress: p
      )
    } else {
      let v = (p - snapProgress) / (1 - snapProgress)
      let aL = lerp(snapAL, finalAL, v)
      let bL = lerp(snapBL, finalBL, v)
      let aR = lerp(snapAR, finalAR, v)
      let bR = lerp(snapBR, finalBR, v)
      let recoil = pow(1 - v, 2.2) * (isReverse ? 0.68 : 0.78)
      return SilkSplitGeometry(
        aL: aL,
        bL: bL,
        aR: aR,
        bR: bR,
        isMerged: false,
        neckY: 0,
        recoil: recoil,
        progress: p
      )
    }
  }

  /// Analytic G1-continuous tangential concave fillet liquid bridge bounded strictly in [-R, +R].
  static func mergedPath(aL: CGFloat, bL: CGFloat, aR: CGFloat, bR: CGFloat, neckY: CGFloat)
    -> CGPath
  {
    let r = radius
    let d = aR - bL
    let minX = min(aL, aR) - r
    let maxX = max(bL, bR) + r
    if d <= 0.1 || (r - neckY) < 0.09 {
      return CGPath(
        roundedRect: CGRect(x: minX, y: -r, width: maxX - minX, height: r * 2),
        cornerWidth: r,
        cornerHeight: r,
        transform: nil
      )
    }

    let dHalf = d * 0.5
    let minFillet: CGFloat = 5.5
    let sumR = r + minFillet
    let ySafe = dHalf < sumR ? max(0, sqrt(max(0, sumR * sumR - dHalf * dHalf)) - minFillet) : 0
    let ny = max(neckY, ySafe)
    if (r - ny) < 0.09 {
      return CGPath(
        roundedRect: CGRect(x: minX, y: -r, width: maxX - minX, height: r * 2),
        cornerWidth: r,
        cornerHeight: r,
        transform: nil
      )
    }

    let rf = (dHalf * dHalf + ny * ny - r * r) / (2 * (r - ny))
    let yf = ny + rf
    let theta = atan2(yf, dHalf)
    let xm = (bL + aR) * 0.5

    // Note: AppKit / CGContext non-flipped coordinates have +Y pointing UP.
    let path = CGMutablePath()
    path.move(to: CGPoint(x: aL, y: r))
    if bL > aL { path.addLine(to: CGPoint(x: bL, y: r)) }
    path.addArc(
      center: CGPoint(x: bL, y: 0), radius: r, startAngle: .pi * 0.5, endAngle: theta,
      clockwise: true)
    path.addArc(
      center: CGPoint(x: xm, y: yf), radius: rf, startAngle: .pi + theta, endAngle: -theta,
      clockwise: false)
    path.addArc(
      center: CGPoint(x: aR, y: 0), radius: r, startAngle: .pi - theta, endAngle: .pi * 0.5,
      clockwise: true)
    if bR > aR { path.addLine(to: CGPoint(x: bR, y: r)) }
    path.addArc(
      center: CGPoint(x: bR, y: 0), radius: r, startAngle: .pi * 0.5, endAngle: -.pi * 0.5,
      clockwise: true)
    if bR > aR { path.addLine(to: CGPoint(x: aR, y: -r)) }
    path.addArc(
      center: CGPoint(x: aR, y: 0), radius: r, startAngle: -.pi * 0.5, endAngle: -(.pi - theta),
      clockwise: true)
    path.addArc(
      center: CGPoint(x: xm, y: -yf), radius: rf, startAngle: theta, endAngle: .pi - theta,
      clockwise: false)
    path.addArc(
      center: CGPoint(x: bL, y: 0), radius: r, startAngle: -theta, endAngle: -.pi * 0.5,
      clockwise: true)
    if bL > aL { path.addLine(to: CGPoint(x: aL, y: -r)) }
    path.addArc(
      center: CGPoint(x: aL, y: 0), radius: r, startAngle: -.pi * 0.5, endAngle: .pi * 0.5,
      clockwise: true)
    path.closeSubpath()
    return path
  }

  /// Separated pod path with smooth surface-tension droplet nose recoil right after pinch-off.
  static func recoilingPodPath(a: CGFloat, b: CGFloat, facingRight: Bool, recoil: CGFloat) -> CGPath
  {
    let r = radius
    let bulge = 3.0 * recoil
    if abs(bulge) < 0.08 {
      return CGPath(
        roundedRect: CGRect(x: a - r, y: -r, width: (b - a) + r * 2, height: r * 2),
        cornerWidth: r,
        cornerHeight: r,
        transform: nil
      )
    }

    let kBase = 0.55228475 * r
    let clamped = max(-0.2, min(1.0, recoil))
    let kTip = kBase * (1 - 0.28 * clamped)
    let kShoulder = kBase * (1 + 0.12 * clamped)

    let path = CGMutablePath()
    if facingRight {
      let tipX = b + r + bulge
      path.move(to: CGPoint(x: a, y: r))
      if b > a { path.addLine(to: CGPoint(x: b, y: r)) }
      path.addCurve(
        to: CGPoint(x: tipX, y: 0),
        control1: CGPoint(x: b + kShoulder, y: r),
        control2: CGPoint(x: tipX, y: kTip)
      )
      path.addCurve(
        to: CGPoint(x: b, y: -r),
        control1: CGPoint(x: tipX, y: -kTip),
        control2: CGPoint(x: b + kShoulder, y: -r)
      )
      if b > a { path.addLine(to: CGPoint(x: a, y: -r)) }
      path.addArc(
        center: CGPoint(x: a, y: 0), radius: r, startAngle: -.pi * 0.5, endAngle: .pi * 0.5,
        clockwise: true)
    } else {
      let tipX = a - r - bulge
      path.move(to: CGPoint(x: a, y: r))
      if b > a { path.addLine(to: CGPoint(x: b, y: r)) }
      path.addArc(
        center: CGPoint(x: b, y: 0), radius: r, startAngle: .pi * 0.5, endAngle: -.pi * 0.5,
        clockwise: true)
      if b > a { path.addLine(to: CGPoint(x: a, y: -r)) }
      path.addCurve(
        to: CGPoint(x: tipX, y: 0),
        control1: CGPoint(x: a - kShoulder, y: -r),
        control2: CGPoint(x: tipX, y: -kTip)
      )
      path.addCurve(
        to: CGPoint(x: a, y: r),
        control1: CGPoint(x: tipX, y: kTip),
        control2: CGPoint(x: a - kShoulder, y: r)
      )
    }
    path.closeSubpath()
    return path
  }
}

// MARK: - Non-Activating Floating Capsule Panel
@MainActor
final class CapsulePanel: NSPanel {
  static let shadowMargin: CGFloat = 26
  static let defaultBottomInset: CGFloat = 34

  var onClickNotice: (() -> Void)?
  var onConfirmPendingCopy: (() -> Void)?
  var onDismissPendingCopy: (() -> Void)?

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
    isMovableByWindowBackground = false
    collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .stationary]
    appearance = NSAppearance(named: .darkAqua)

    capsuleView.frame = NSRect(origin: .zero, size: frameSize)
    capsuleView.autoresizingMask = [.width, .height]
    capsuleView.onClickNotice = { [weak self] in self?.onClickNotice?() }
    capsuleView.onConfirmPendingCopy = { [weak self] in self?.onConfirmPendingCopy?() }
    capsuleView.onDismissPendingCopy = { [weak self] in self?.onDismissPendingCopy?() }
    capsuleView.onDragFinished = { [weak self] in self?.persistCurrentOffset() }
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
        ctx.timingFunction = CAMediaTimingFunction(name: .easeInEaseOut)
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

  func persistCurrentOffset() {
    guard let area = (screen ?? targetScreen())?.visibleFrame else { return }
    UserDefaults.standard.set(frame.midX - area.midX, forKey: "hudX")
    UserDefaults.standard.set(
      frame.minY - (area.minY + Self.defaultBottomInset - Self.shadowMargin), forKey: "hudY")
  }
}

// MARK: - Airy Optical Glass & Plan 2 Cryo Rim Gooey Split View
@MainActor
final class OpticalCapsuleView: NSView {
  var onClickNotice: (() -> Void)?
  var onConfirmPendingCopy: (() -> Void)?
  var onDismissPendingCopy: (() -> Void)?
  var onDragFinished: (() -> Void)?

  var state = CapsuleVisualState() {
    didSet {
      let phaseChanged = oldValue.phase != state.phase
      if phaseChanged {
        let now = Date.timeIntervalSinceReferenceDate
        canvasView.phaseEnteredAt = now
        cryoOverlayView.phaseEnteredAt = now
        if state.phase != .listening {
          displayLevel = 0
        }
        if state.phase != .awaitingCopy {
          hoverZone = .none
          pressedZone = .none
        }
      }
      if phaseChanged || oldValue.handsFree != state.handsFree
        || oldValue.clipboardRoute != state.clipboardRoute
      {
        updateBackdropMode()
        startAnimatingIfNeeded()
        outerShadowAndHaloView.needsDisplay = true
        canvasView.needsDisplay = true
        cryoOverlayView.needsDisplay = true
      }
    }
  }

  private var displayLevel: Double = 0
  private var hoverZone: SplitHoverZone = .none {
    didSet {
      if oldValue != hoverZone {
        cryoOverlayView.hoverZone = hoverZone
        syncSplitBlurFrames()
        cryoOverlayView.needsDisplay = true
        updateCursorForHover()
      }
    }
  }
  private var pressedZone: SplitHoverZone = .none {
    didSet {
      if oldValue != pressedZone {
        cryoOverlayView.pressedZone = pressedZone
        syncSplitBlurFrames()
        cryoOverlayView.needsDisplay = true
      }
    }
  }

  // Strictly outside-pill drop shadow & ambient halo (never clouds the glass interior)
  private let outerShadowAndHaloView = OuterAmbientLiftView()
  private let visualEffect = NSVisualEffectView()
  private let canvasView = AiryOpticalCanvasView()

  // Native twin behind-window frosted glass backdrops aligned to separated Cryo Rim pods
  private let leftSplitBlur = NSVisualEffectView()
  private let rightSplitBlur = NSVisualEffectView()
  private let cryoOverlayView = CryoSplitOverlayView()

  private var displayTimer: Timer?
  private var currentTimerInterval: TimeInterval?
  private var lastLoggedOuterLevel: Double = -1
  private var lastSplitBlurKey: SplitBlurLayoutKey?
  private var trackingArea: NSTrackingArea?

  private struct SplitBlurLayoutKey: Equatable {
    let visible: Bool
    let left: NSRect?
    let right: NSRect?
    let hasLiveBackdropBlur: Bool
  }

  // Unified click + drag state
  private var mouseDownLocation: NSPoint?
  private var mouseDownScreenPoint: NSPoint?
  private var windowOriginAtMouseDown: NSPoint?
  private var isDraggingWindow = false

  override var mouseDownCanMoveWindow: Bool { false }
  override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

  override init(frame frameRect: NSRect) {
    super.init(frame: frameRect)
    wantsLayer = true
    appearance = NSAppearance(named: .darkAqua)
    layer?.masksToBounds = false

    // Soft lifted drop shadow + delicate ambient lift strictly OUTSIDE the pill perimeter
    outerShadowAndHaloView.wantsLayer = true
    outerShadowAndHaloView.providerState = { [weak self] in
      self?.effectiveState() ?? CapsuleVisualState()
    }
    addSubview(outerShadowAndHaloView)

    // Native behind-window airy frosted glass housing (single-capsule phases)
    configureBlurView(visualEffect)
    addSubview(visualEffect)

    // Single-layer sheer optical canvas (dual wave strings, finalizing packet, ✓, empty, notice)
    canvasView.wantsLayer = true
    canvasView.providerState = { [weak self] in self?.effectiveState() ?? CapsuleVisualState() }
    visualEffect.addSubview(canvasView)

    // Twin native frosted glass backdrops for separated Plan 2 Cryo Rim pods
    configureBlurView(leftSplitBlur)
    configureBlurView(rightSplitBlur)
    leftSplitBlur.isHidden = true
    rightSplitBlur.isHidden = true
    addSubview(leftSplitBlur)
    addSubview(rightSplitBlur)

    // Full-bounds Cryo Rim Gooey Split canvas (liquid bridge, Fresnel ice rim, halos, icons)
    cryoOverlayView.wantsLayer = true
    cryoOverlayView.providerState = { [weak self] in
      self?.effectiveState() ?? CapsuleVisualState()
    }
    cryoOverlayView.isHidden = true
    addSubview(cryoOverlayView)
  }

  required init?(coder: NSCoder) { nil }

  private func configureBlurView(_ view: NSVisualEffectView) {
    view.material = .hudWindow
    view.blendingMode = .behindWindow
    view.state = .active
    view.appearance = NSAppearance(named: .darkAqua)
    view.wantsLayer = true
    view.layer?.masksToBounds = true
  }

  private var usesCryoSplitRenderer: Bool {
    switch state.phase {
    case .awaitingCopy, .feedback(.clipboard): true
    default: false
    }
  }

  private func effectiveState() -> CapsuleVisualState {
    var copy = state
    copy.level = canvasView.fixedTime != nil ? state.level : displayLevel
    return copy
  }

  private func updateBackdropMode() {
    let cryo = usesCryoSplitRenderer
    outerShadowAndHaloView.isHidden = cryo
    visualEffect.isHidden = cryo
    cryoOverlayView.isHidden = !cryo
    syncSplitBlurFrames()
  }

  private func syncSplitBlurFrames() {
    guard usesCryoSplitRenderer else {
      let key = SplitBlurLayoutKey(
        visible: false, left: nil, right: nil, hasLiveBackdropBlur: false)
      guard lastSplitBlurKey != key else { return }
      lastSplitBlurKey = key
      CATransaction.begin()
      CATransaction.setDisableActions(true)
      leftSplitBlur.isHidden = true
      rightSplitBlur.isHidden = true
      CATransaction.commit()
      cryoOverlayView.hasLiveBackdropBlur = false
      return
    }
    let split = cryoOverlayView.currentSplitBlurFrames(in: bounds)
    let hasWindow = (window != nil)
    if let left = split.left, let right = split.right {
      let key = SplitBlurLayoutKey(
        visible: true, left: left, right: right, hasLiveBackdropBlur: hasWindow)
      guard lastSplitBlurKey != key else { return }
      lastSplitBlurKey = key
      CATransaction.begin()
      CATransaction.setDisableActions(true)
      leftSplitBlur.isHidden = false
      rightSplitBlur.isHidden = false
      leftSplitBlur.frame = left
      leftSplitBlur.layer?.cornerRadius = left.height * 0.5
      rightSplitBlur.frame = right
      rightSplitBlur.layer?.cornerRadius = right.height * 0.5
      CATransaction.commit()
      cryoOverlayView.hasLiveBackdropBlur = hasWindow
    } else {
      let key = SplitBlurLayoutKey(
        visible: false, left: nil, right: nil, hasLiveBackdropBlur: false)
      guard lastSplitBlurKey != key else { return }
      lastSplitBlurKey = key
      CATransaction.begin()
      CATransaction.setDisableActions(true)
      leftSplitBlur.isHidden = true
      rightSplitBlur.isHidden = true
      CATransaction.commit()
      cryoOverlayView.hasLiveBackdropBlur = false
    }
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
    let m = CapsulePanel.shadowMargin
    let pillRect = bounds.insetBy(dx: m, dy: m)
    let radius = pillRect.height / 2

    outerShadowAndHaloView.frame = bounds
    outerShadowAndHaloView.pillRect = pillRect
    outerShadowAndHaloView.needsDisplay = true

    visualEffect.frame = pillRect
    visualEffect.layer?.cornerRadius = radius
    canvasView.frame = visualEffect.bounds
    canvasView.hasLiveBackdropBlur = (window != nil)
    canvasView.needsDisplay = true

    cryoOverlayView.frame = bounds
    syncSplitBlurFrames()
    cryoOverlayView.needsDisplay = true
  }

  func updateLevel(_ level: Double) {
    state.level = level
  }

  /// Adaptive animation frame interval:
  /// - 60 fps during active listening / finalizing / transitions / notice
  /// - 24 fps during settled `.awaitingCopy` slow ambient breath (`elapsed >= 0.65s`)
  /// - nil (0 fps) when idle, Reduce Motion enabled, or settled `.empty` / `.feedback` static frame
  private func desiredFrameInterval(now: TimeInterval = Date.timeIntervalSinceReferenceDate)
    -> TimeInterval?
  {
    guard !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion else { return nil }
    let elapsed = max(0, now - canvasView.phaseEnteredAt)
    switch state.phase {
    case .idle:
      return nil
    case .listening, .finalizing, .delivering, .notice:
      return 1.0 / 60.0
    case .awaitingCopy:
      return elapsed < 0.65 ? (1.0 / 60.0) : (1.0 / 24.0)
    case .feedback(let dest):
      let activeLimit: TimeInterval = (dest == .clipboard) ? 0.72 : 0.38
      return elapsed < activeLimit ? (1.0 / 60.0) : nil
    case .empty:
      return elapsed < 0.28 ? (1.0 / 60.0) : nil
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
      let timer = Timer(timeInterval: interval, repeats: true) { [weak self] _ in
        MainActor.assumeIsolated {
          self?.tickFrame()
        }
      }
      displayTimer = timer
      RunLoop.main.add(timer, forMode: .common)
    } else {
      stopAnimating()
      displayLevel = state.level
      syncSplitBlurFrames()
      outerShadowAndHaloView.needsDisplay = true
      canvasView.needsDisplay = true
      cryoOverlayView.needsDisplay = true
    }
  }

  private func tickFrame() {
    let target = state.phase == .listening ? state.level : 0
    let alpha = target > displayLevel ? 0.36 : 0.16
    displayLevel += (target - displayLevel) * alpha

    if usesCryoSplitRenderer {
      syncSplitBlurFrames()
      cryoOverlayView.needsDisplay = true
    } else {
      // Only redraw OuterAmbientLiftView during ticks when `.listening` halo intensity actually moves;
      // static phases (.finalizing, .delivering, .empty, .feedback, .notice) already drew on phase entry.
      if state.phase == .listening && abs(displayLevel - lastLoggedOuterLevel) > 0.002 {
        lastLoggedOuterLevel = displayLevel
        outerShadowAndHaloView.needsDisplay = true
      }
      canvasView.needsDisplay = true
    }

    // Re-evaluate adaptive FPS (e.g., step settled .awaitingCopy 60->24fps or stop settled .empty/.feedback).
    let nextInterval = desiredFrameInterval()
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
    let zones = cryoOverlayView.interactiveRects(in: bounds)
    if zones.copy.contains(local) { return .copy }
    if zones.dismiss.contains(local) { return .dismiss }
    return .none
  }

  private func updateCursorForHover() {
    if state.phase == .awaitingCopy && hoverZone != .none {
      NSCursor.pointingHand.set()
    } else if case .notice = state.phase {
      NSCursor.pointingHand.set()
    } else {
      NSCursor.arrow.set()
    }
  }

  override func mouseMoved(with event: NSEvent) {
    hoverZone = hitTestZone(at: event.locationInWindow)
  }

  override func mouseExited(with event: NSEvent) {
    hoverZone = .none
    if !isDraggingWindow {
      pressedZone = .none
    }
  }

  override func mouseDown(with event: NSEvent) {
    mouseDownLocation = event.locationInWindow
    mouseDownScreenPoint = NSEvent.mouseLocation
    windowOriginAtMouseDown = window?.frame.origin
    isDraggingWindow = false
    if state.phase == .awaitingCopy {
      let zone = hitTestZone(at: event.locationInWindow)
      hoverZone = zone
      pressedZone = zone
    }
  }

  override func mouseDragged(with event: NSEvent) {
    guard let startScreen = mouseDownScreenPoint, let startOrigin = windowOriginAtMouseDown else {
      return
    }
    let currentScreen = NSEvent.mouseLocation
    let dx = currentScreen.x - startScreen.x
    let dy = currentScreen.y - startScreen.y
    if !isDraggingWindow && hypot(dx, dy) >= 4.0 {
      isDraggingWindow = true
      pressedZone = .none
    }
    if isDraggingWindow {
      window?.setFrameOrigin(NSPoint(x: startOrigin.x + dx, y: startOrigin.y + dy))
    }
  }

  override func mouseUp(with event: NSEvent) {
    let wasDragging = isDraggingWindow
    let start = mouseDownLocation
    let initialPressed = pressedZone

    mouseDownLocation = nil
    mouseDownScreenPoint = nil
    windowOriginAtMouseDown = nil
    isDraggingWindow = false
    pressedZone = .none

    if wasDragging {
      onDragFinished?()
      return
    }

    guard let start else { return }
    let dx = abs(event.locationInWindow.x - start.x)
    let dy = abs(event.locationInWindow.y - start.y)
    guard dx < 4 && dy < 4 else { return }

    if state.phase == .awaitingCopy {
      let releaseZone = hitTestZone(at: event.locationInWindow)
      let triggered = releaseZone != .none ? releaseZone : initialPressed
      switch triggered {
      case .copy:
        onConfirmPendingCopy?()
      case .dismiss:
        onDismissPendingCopy?()
      case .none:
        break
      }
    } else if case .notice = state.phase {
      onClickNotice?()
    }
  }

  /// Renders a deterministic Retina snapshot for automated visual verification tests.
  func renderSnapshot(
    state: CapsuleVisualState,
    time: TimeInterval = 0.85,
    phaseElapsed: TimeInterval = 0.28,
    hoverZone: SplitHoverZone = .none
  ) -> NSBitmapImageRep? {
    self.state = state
    self.displayLevel = state.level
    self.hoverZone = hoverZone
    let pill = state.pillSize
    let pad = CapsulePanel.shadowMargin
    let total = CGSize(width: pill.width + pad * 2, height: pill.height + pad * 2)
    frame = NSRect(origin: .zero, size: total)
    outerShadowAndHaloView.fixedTime = time
    canvasView.fixedTime = time
    canvasView.phaseEnteredAt = time - phaseElapsed
    canvasView.hasLiveBackdropBlur = false
    cryoOverlayView.fixedTime = time
    cryoOverlayView.phaseEnteredAt = time - phaseElapsed
    cryoOverlayView.hoverZone = hoverZone
    cryoOverlayView.hasLiveBackdropBlur = false
    updateBackdropMode()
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
    outerShadowAndHaloView.fixedTime = nil
    canvasView.fixedTime = nil
    cryoOverlayView.fixedTime = nil
    return rep
  }
}

// MARK: - Shared Static CoreGraphics Caches & Precomputed Window LUTs (Workstream 6)
@MainActor
private enum HUDRenderCache {
  static let deviceRGB: CGColorSpace = CGColorSpaceCreateDeviceRGB()

  static let airGlazeGrad: CGGradient? = CGGradient(
    colorsSpace: deviceRGB,
    colors: [
      NSColor(white: 1.0, alpha: 0.12).cgColor,
      NSColor(white: 1.0, alpha: 0.03).cgColor,
    ] as CFArray,
    locations: [0.0, 1.0]
  )

  static let airSheenGrad: CGGradient? = CGGradient(
    colorsSpace: deviceRGB,
    colors: [
      NSColor(white: 1.0, alpha: 0.20).cgColor,
      NSColor(white: 1.0, alpha: 0.04).cgColor,
      NSColor(white: 1.0, alpha: 0.0).cgColor,
    ] as CFArray,
    locations: [0.0, 0.55, 1.0]
  )

  static let mergedMistGrad: CGGradient? = CGGradient(
    colorsSpace: deviceRGB,
    colors: [
      NSColor(red: 0.71, green: 0.89, blue: 1.0, alpha: 0.10).cgColor,
      NSColor(red: 0.71, green: 0.89, blue: 1.0, alpha: 0.0).cgColor,
    ] as CFArray,
    locations: [0.0, 1.0]
  )

  static let mergedSheenGrad: CGGradient? = CGGradient(
    colorsSpace: deviceRGB,
    colors: [
      NSColor(white: 1.0, alpha: 0.21).cgColor,
      NSColor(white: 1.0, alpha: 0.04).cgColor,
      NSColor(white: 1.0, alpha: 0.0).cgColor,
    ] as CFArray,
    locations: [0.0, 0.55, 1.0]
  )

  static let mergedRimGrad: CGGradient? = CGGradient(
    colorsSpace: deviceRGB,
    colors: [
      NSColor(red: 0.91, green: 0.96, blue: 1.0, alpha: 0.56).cgColor,
      NSColor(red: 0.73, green: 0.89, blue: 1.0, alpha: 0.18).cgColor,
      NSColor(white: 1.0, alpha: 0.24).cgColor,
    ] as CFArray,
    locations: [0.0, 0.48, 1.0]
  )

  static let rimSetupGrad: CGGradient? = CGGradient(
    colorsSpace: deviceRGB,
    colors: [
      NSColor(red: 0.92, green: 0.79, blue: 0.56, alpha: 0.62).cgColor,
      NSColor(red: 0.92, green: 0.95, blue: 1.0, alpha: 0.14).cgColor,
      NSColor(white: 1.0, alpha: 0.22).cgColor,
    ] as CFArray,
    locations: [0.0, 0.48, 1.0]
  )

  static let rimErrorGrad: CGGradient? = CGGradient(
    colorsSpace: deviceRGB,
    colors: [
      NSColor(red: 0.94, green: 0.62, blue: 0.58, alpha: 0.62).cgColor,
      NSColor(red: 0.92, green: 0.95, blue: 1.0, alpha: 0.14).cgColor,
      NSColor(white: 1.0, alpha: 0.22).cgColor,
    ] as CFArray,
    locations: [0.0, 0.48, 1.0]
  )

  static let rimHandsFreeGrad: CGGradient? = CGGradient(
    colorsSpace: deviceRGB,
    colors: [
      NSColor(red: 1.0, green: 0.73, blue: 0.70, alpha: 0.68).cgColor,
      NSColor(red: 0.96, green: 0.65, blue: 0.62, alpha: 0.22).cgColor,
      NSColor(red: 1.0, green: 0.77, blue: 0.75, alpha: 0.32).cgColor,
    ] as CFArray,
    locations: [0.0, 0.48, 1.0]
  )

  static let rimFinalizingGrad: CGGradient? = CGGradient(
    colorsSpace: deviceRGB,
    colors: [
      NSColor(red: 0.87, green: 0.95, blue: 1.0, alpha: 0.54).cgColor,
      NSColor(red: 0.73, green: 0.89, blue: 1.0, alpha: 0.18).cgColor,
      NSColor(white: 1.0, alpha: 0.24).cgColor,
    ] as CFArray,
    locations: [0.0, 0.48, 1.0]
  )

  static let rimDefaultGrad: CGGradient? = CGGradient(
    colorsSpace: deviceRGB,
    colors: [
      NSColor(white: 1.0, alpha: 0.48).cgColor,
      NSColor(red: 0.92, green: 0.95, blue: 1.0, alpha: 0.14).cgColor,
      NSColor(white: 1.0, alpha: 0.22).cgColor,
    ] as CFArray,
    locations: [0.0, 0.48, 1.0]
  )

  /// Precomputed `pow(sin(u * .pi), 1.12)` for `steps = 68` (eliminates 345 `pow()`/frame).
  static let listeningWindowLUT: [Double] = (0...68).map { i in
    let u = Double(i) / 68.0
    return pow(sin(u * .pi), 1.12)
  }

  /// Precomputed `sin(u * .pi)` for finalizing pulse `steps = 54`.
  static let finalizingWindowLUT: [Double] = (0...54).map { i in
    let u = Double(i) / 54.0
    return sin(u * .pi)
  }

  /// Precomputed `pow(sin(u * .pi * 0.85), 1.3) * (1.0 - pow(u, 1.8))` for funnel silk `steps = 40`.
  static let funnelWindowLUT: [Double] = (0...40).map { i in
    let u = Double(i) / 40.0
    return pow(sin(u * .pi * 0.85), 1.3) * (1.0 - pow(u, 1.8))
  }
}

// MARK: - Airy Outer Drop Shadow & Ambient Lift (Strictly Outside Pill Perimeter via Even-Odd Clip)
@MainActor
private final class OuterAmbientLiftView: NSView {
  private struct DropShadowCacheKey: Equatable {
    let boundsSize: CGSize
    let pillRect: CGRect
    let scale: CGFloat
  }

  var providerState: () -> CapsuleVisualState = { CapsuleVisualState() }
  var pillRect: NSRect = .zero
  var fixedTime: TimeInterval?

  private var cachedShadowKey: DropShadowCacheKey?
  private var cachedShadowImage: CGImage?

  override var isFlipped: Bool { false }

  private func staticDropShadowImage(pillPath: CGPath, scale: CGFloat) -> CGImage? {
    let key = DropShadowCacheKey(boundsSize: bounds.size, pillRect: pillRect, scale: scale)
    if cachedShadowKey == key, let cached = cachedShadowImage {
      return cached
    }
    let pxW = max(1, Int(ceil(bounds.width * scale)))
    let pxH = max(1, Int(ceil(bounds.height * scale)))
    guard
      let offCtx = CGContext(
        data: nil,
        width: pxW,
        height: pxH,
        bitsPerComponent: 8,
        bytesPerRow: 0,
        space: HUDRenderCache.deviceRGB,
        bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
      )
    else { return nil }
    offCtx.scaleBy(x: scale, y: scale)
    offCtx.addRect(bounds)
    offCtx.addPath(pillPath)
    offCtx.clip(using: .evenOdd)
    // CoreGraphics `setShadow` takes offset & blur in base (device) space, unaffected by CTM scale.
    offCtx.setShadow(
      offset: CGSize(width: 0, height: -7 * scale),
      blur: 18 * scale,
      color: NSColor(white: 0.0, alpha: 0.34).cgColor
    )
    offCtx.setFillColor(NSColor.black.cgColor)
    offCtx.addPath(pillPath)
    offCtx.fillPath()
    let img = offCtx.makeImage()
    cachedShadowKey = key
    cachedShadowImage = img
    return img
  }

  override func draw(_ dirtyRect: NSRect) {
    guard let ctx = NSGraphicsContext.current?.cgContext, pillRect.width > 0 else { return }
    let state = providerState()
    if state.phase == .idle || state.phase == .awaitingCopy {
      return
    }

    let pillPath = CGPath(
      roundedRect: pillRect,
      cornerWidth: pillRect.height / 2,
      cornerHeight: pillRect.height / 2,
      transform: nil
    )

    // 1. Weightless outer drop shadow strictly outside pill perimeter (cached alpha-masked CGImage
    //    keyed by bounds/pillRect/scale — never rasterizes NSVisualEffectView or covers glass!)
    let backingScale = max(
      1.0,
      min(3.0, round(hypot(ctx.userSpaceToDeviceSpaceTransform.a, ctx.userSpaceToDeviceSpaceTransform.b)))
    )
    if let shadowImg = staticDropShadowImage(pillPath: pillPath, scale: backingScale) {
      ctx.draw(shadowImg, in: bounds)
    } else {
      ctx.saveGState()
      ctx.addRect(bounds)
      ctx.addPath(pillPath)
      ctx.clip(using: .evenOdd)
      ctx.setShadow(
        offset: CGSize(width: 0, height: -7),
        blur: 18,
        color: NSColor(white: 0.0, alpha: 0.34).cgColor
      )
      ctx.setFillColor(NSColor.black.cgColor)
      ctx.addPath(pillPath)
      ctx.fillPath()
      ctx.restoreGState()
    }

    // 2. Subtle diffused outer optical halo for active listening / notice states
    switch state.phase {
    case .feedback, .empty:
      return
    default:
      break
    }

    let clamped = min(1.0, max(0.0, state.level))
    let env = state.phase == .listening ? max(0.12, pow(clamped, 0.72)) : 0.14

    let haloColor: NSColor
    if case .notice(let signal) = state.phase {
      haloColor =
        signal.isSetupRequired
        ? NSColor(red: 0.85, green: 0.72, blue: 0.48, alpha: 0.22)
        : NSColor(red: 0.86, green: 0.52, blue: 0.48, alpha: 0.24)
    } else if state.handsFree && state.phase == .listening {
      haloColor = NSColor(red: 0.96, green: 0.53, blue: 0.50, alpha: 0.18 + env * 0.14)
    } else {
      haloColor = NSColor(red: 0.71, green: 0.89, blue: 1.0, alpha: 0.12 + env * 0.12)
    }

    ctx.saveGState()
    ctx.addRect(bounds)
    ctx.addPath(pillPath)
    ctx.clip(using: .evenOdd)
    ctx.setShadow(offset: .zero, blur: 15, color: haloColor.cgColor)
    ctx.setFillColor(NSColor.black.cgColor)
    ctx.addPath(pillPath)
    ctx.fillPath()
    ctx.restoreGState()
  }
}

// MARK: - Plan B-4 Tethered Silk Renderer (Zero-Text Harmonic Glass + Luminous Air-Gap Silk Tether)
@MainActor
private final class CryoSplitOverlayView: NSView {
  var providerState: () -> CapsuleVisualState = { CapsuleVisualState() }
  var fixedTime: TimeInterval?
  var phaseEnteredAt: TimeInterval = Date.timeIntervalSinceReferenceDate
  var hoverZone: SplitHoverZone = .none
  var pressedZone: SplitHoverZone = .none
  var hasLiveBackdropBlur: Bool = false

  /// Reusable scratch point buffers (5 strands x 69 vertices) — zero per-frame array allocations.
  private var scratchCurves: [[CGPoint]] = Array(
    repeating: Array(repeating: .zero, count: 69),
    count: 5
  )

  override var isFlipped: Bool { false }

  private func currentElapsed(now: TimeInterval) -> TimeInterval {
    max(0, now - phaseEnteredAt)
  }

  private func currentKinematics(state: CapsuleVisualState, now: TimeInterval)
    -> (kin: SilkSplitGeometry, reverseDoneElapsed: TimeInterval?)
  {
    let reduced = fixedTime == nil && NSWorkspace.shared.accessibilityDisplayShouldReduceMotion
    let elapsed = currentElapsed(now: now)

    switch state.phase {
    case .awaitingCopy:
      let raw = reduced ? 1.0 : min(1.0, elapsed / SilkSplitGeometry.splitDuration)
      let eased = SilkSplitGeometry.easeInOutCubic(CGFloat(raw))
      return (SilkSplitGeometry.evaluate(easedProgress: eased, isReverse: false), nil)

    case .feedback(.clipboard):
      let mergeDur = reduced ? 0.0 : SilkSplitGeometry.reverseMergeDuration
      if elapsed < mergeDur && mergeDur > 0 {
        let revEased = 1.0 - SilkSplitGeometry.easeInOutCubic(CGFloat(elapsed / mergeDur))
        return (SilkSplitGeometry.evaluate(easedProgress: revEased, isReverse: true), nil)
      }
      return (
        SilkSplitGeometry.evaluate(easedProgress: 0, isReverse: true),
        max(0, elapsed - mergeDur)
      )

    default:
      return (SilkSplitGeometry.evaluate(easedProgress: 1.0, isReverse: false), nil)
    }
  }

  /// Returns exact behind-window blur frames once pods are cleanly separated with settled corners,
  /// scaled in exact lockstep with hover/press transforms so frosted edges never double-fringe.
  func currentSplitBlurFrames(in containerBounds: NSRect) -> (left: NSRect?, right: NSRect?) {
    let state = providerState()
    guard state.phase == .awaitingCopy else { return (nil, nil) }
    let now = fixedTime ?? Date.timeIntervalSinceReferenceDate
    let result = currentKinematics(state: state, now: now)
    guard !result.kin.isMerged, result.kin.recoil < 0.06 else { return (nil, nil) }
    let cx = containerBounds.midX
    let cy = containerBounds.midY

    let leftScale: CGFloat = pressedZone == .dismiss ? 0.95 : (hoverZone == .dismiss ? 1.03 : 1.0)
    let rightScale: CGFloat = pressedZone == .copy ? 0.94 : (hoverZone == .copy ? 1.04 : 1.0)

    func scaled(_ rect: CGRect, by s: CGFloat) -> NSRect {
      let nw = rect.width * s
      let nh = rect.height * s
      return NSRect(
        x: cx + rect.midX - nw * 0.5,
        y: cy + rect.midY - nh * 0.5,
        width: nw,
        height: nh
      )
    }

    return (
      left: scaled(result.kin.leftRect, by: leftScale),
      right: scaled(result.kin.rightRect, by: rightScale)
    )
  }

  func interactiveRects(in containerBounds: NSRect) -> (dismiss: NSRect, copy: NSRect) {
    let now = fixedTime ?? Date.timeIntervalSinceReferenceDate
    let kin = currentKinematics(state: providerState(), now: now).kin
    let cx = containerBounds.midX
    let cy = containerBounds.midY
    return (
      dismiss: kin.leftRect.offsetBy(dx: cx, dy: cy).insetBy(dx: -3, dy: -3),
      copy: kin.rightRect.offsetBy(dx: cx, dy: cy).insetBy(dx: -3, dy: -3)
    )
  }

  override func draw(_ dirtyRect: NSRect) {
    guard let ctx = NSGraphicsContext.current?.cgContext else { return }
    let state = providerState()
    let now = fixedTime ?? Date.timeIntervalSinceReferenceDate
    let (kin, mergeDoneElapsed) = currentKinematics(state: state, now: now)

    ctx.saveGState()
    ctx.translateBy(x: bounds.midX, y: bounds.midY)

    if let checkElapsed = mergeDoneElapsed {
      drawPostMergeCompletion(elapsed: checkElapsed, ctx: ctx)
      ctx.restoreGState()
      return
    }

    let isReverse = (state.phase == .feedback(.clipboard))
    let reduced = fixedTime == nil && NSWorkspace.shared.accessibilityDisplayShouldReduceMotion
    let slowBreath: CGFloat = reduced ? 0.5 : CGFloat(0.5 + 0.5 * sin(now * 1.55))
    let sweepCycle = now.truncatingRemainder(dividingBy: 3.8) / 3.8
    let sweepPhase: CGFloat? =
      (!isReverse && !kin.isMerged && sweepCycle >= 0 && sweepCycle < 0.24)
      ? CGFloat(sweepCycle / 0.24)
      : nil

    if kin.isMerged {
      drawMergedSilkBridge(
        kin: kin,
        now: now,
        isReverse: isReverse,
        ctx: ctx
      )
    } else {
      let hoverDismiss = (state.phase == .awaitingCopy && hoverZone == .dismiss)
      let pressDismiss = (state.phase == .awaitingCopy && pressedZone == .dismiss)
      let hoverCopy = (state.phase == .awaitingCopy && hoverZone == .copy)
      let pressCopy = (state.phase == .awaitingCopy && pressedZone == .copy)
      let leftScale: CGFloat = pressDismiss ? 0.95 : (hoverDismiss ? 1.03 : 1.0)
      let rightScale: CGFloat = pressCopy ? 0.94 : (hoverCopy ? 1.04 : 1.0)
      let useLiveBlur = hasLiveBackdropBlur && kin.recoil < 0.06
      let baseAlpha: CGFloat = useLiveBlur ? 0.16 : 0.42

      // 1. Living gossamer silk tether suspended across the 12pt air gap (hidden on dismiss hover)
      if !hoverDismiss {
        let gapStart = kin.bL + SilkSplitGeometry.radius - 1.0
        let gapEnd = kin.aR - SilkSplitGeometry.radius + 1.0
        let tetherAlpha: CGFloat = isReverse ? max(0, min(1, kin.progress)) : 1.0
        drawAirGapSilkTether(
          from: gapStart,
          to: gapEnd,
          now: now,
          breath: slowBreath,
          alpha: tetherAlpha,
          reduced: reduced,
          ctx: ctx
        )
      }

      // 2. Left Pod (84pt): Sheer Plan B silk glass with 3 strands funneling into the right-edge tether
      ctx.saveGState()
      ctx.translateBy(x: kin.leftCenterX, y: 0)
      ctx.scaleBy(x: leftScale, y: leftScale)
      let localAL = kin.aL - kin.leftCenterX
      let localBL = kin.bL - kin.leftCenterX
      let leftPath = SilkSplitGeometry.recoilingPodPath(
        a: localAL, b: localBL, facingRight: true, recoil: kin.recoil)
      paintAiryLensPod(
        path: leftPath,
        x0: localAL - SilkSplitGeometry.radius,
        x1: localBL + SilkSplitGeometry.radius,
        baseVeil: hoverDismiss
          ? NSColor(red: 0.27, green: 0.13, blue: 0.15, alpha: useLiveBlur ? 0.30 : 0.48)
          : NSColor(red: 0.10, green: 0.12, blue: 0.16, alpha: baseAlpha),
        topGlaze: hoverDismiss
          ? NSColor(red: 0.96, green: 0.57, blue: 0.54, alpha: 0.14)
          : NSColor(white: 1.0, alpha: 0.10),
        botGlaze: NSColor(white: 1.0, alpha: 0.02),
        innerGlow: nil,
        innerGlowCenterX: 0,
        rimTop: hoverDismiss
          ? NSColor(red: 1.0, green: 0.68, blue: 0.66, alpha: 0.68)
          : NSColor(white: 1.0, alpha: 0.36),
        rimMid: NSColor(white: 1.0, alpha: 0.11),
        rimBot: NSColor(white: 1.0, alpha: 0.18),
        rimWidth: 0.95,
        meniscusAlpha: 0.16,
        haloColor: nil,
        shadowAlpha: 0.26,
        sweepPhase: nil,
        sweepColor: .clear,
        ctx: ctx
      )
      drawLeftFunnelSilk(
        podWidth: kin.leftWidth,
        now: now,
        alpha: 1.0,
        hoverDismiss: hoverDismiss,
        ctx: ctx
      )
      ctx.restoreGState()

      // 3. Right Pod (46pt): Cohesive Plan B sheer silk glass receiving the luminous tether glow
      ctx.saveGState()
      ctx.translateBy(x: kin.rightCenterX, y: 0)
      ctx.scaleBy(x: rightScale, y: rightScale)
      let localAR = kin.aR - kin.rightCenterX
      let localBR = kin.bR - kin.rightCenterX
      let rightPath = SilkSplitGeometry.recoilingPodPath(
        a: localAR, b: localBR, facingRight: false, recoil: kin.recoil)
      paintAiryLensPod(
        path: rightPath,
        x0: localAR - SilkSplitGeometry.radius,
        x1: localBR + SilkSplitGeometry.radius,
        baseVeil: NSColor(red: 0.10, green: 0.12, blue: 0.16, alpha: baseAlpha),
        topGlaze: hoverCopy
          ? NSColor(red: 0.91, green: 0.96, blue: 1.0, alpha: 0.22)
          : NSColor(red: 0.95, green: 0.98, blue: 1.0, alpha: 0.14 + 0.04 * slowBreath),
        botGlaze: hoverCopy
          ? NSColor(red: 0.71, green: 0.89, blue: 1.0, alpha: 0.10)
          : NSColor(red: 0.71, green: 0.89, blue: 1.0, alpha: 0.04),
        innerGlow: hoverCopy
          ? NSColor(red: 0.76, green: 0.93, blue: 1.0, alpha: 0.28)
          : NSColor(red: 0.71, green: 0.89, blue: 1.0, alpha: 0.18 + 0.08 * slowBreath),
        innerGlowCenterX: localAR - SilkSplitGeometry.radius + 6.0,
        rimTop: hoverCopy
          ? NSColor.white.withAlphaComponent(0.88)
          : NSColor(red: 0.93, green: 0.97, blue: 1.0, alpha: 0.62 + 0.18 * slowBreath),
        rimMid: hoverCopy
          ? NSColor(red: 0.81, green: 0.93, blue: 1.0, alpha: 0.34)
          : NSColor(red: 0.77, green: 0.91, blue: 1.0, alpha: 0.20 + 0.08 * slowBreath),
        rimBot: NSColor(red: 0.88, green: 0.95, blue: 1.0, alpha: 0.32),
        rimWidth: hoverCopy ? 1.12 : 0.98,
        meniscusAlpha: 0.26,
        haloColor: hoverCopy
          ? NSColor(red: 0.75, green: 0.91, blue: 1.0, alpha: 0.30)
          : NSColor(red: 0.71, green: 0.89, blue: 1.0, alpha: 0.13 + 0.08 * slowBreath),
        shadowAlpha: 0.29,
        sweepPhase: sweepPhase,
        sweepColor: NSColor(red: 0.89, green: 0.96, blue: 1.0, alpha: 0.26),
        ctx: ctx
      )
      drawDoubleCopyGlyph(
        center: .zero,
        scale: 1.08,
        color: hoverCopy
          ? NSColor.white
          : NSColor(red: 0.96, green: 0.98, blue: 1.0, alpha: 0.88 + 0.10 * slowBreath),
        glowColor: hoverCopy
          ? NSColor(red: 0.77, green: 0.93, blue: 1.0, alpha: 0.65)
          : NSColor(red: 0.71, green: 0.89, blue: 1.0, alpha: 0.34),
        ctx: ctx
      )
      ctx.restoreGState()
    }

    ctx.restoreGState()
  }

  /// Draws the gossamer glowing silk bridge spanning the 12pt air gap between the separated pods,
  /// with a delicate light bead drifting smoothly from left chamber to right copy bead.
  private func drawAirGapSilkTether(
    from x0: CGFloat,
    to x1: CGFloat,
    now: TimeInterval,
    breath: CGFloat,
    alpha: CGFloat,
    reduced: Bool,
    ctx: CGContext
  ) {
    guard x1 > x0, alpha > 0.01 else { return }
    let midX = (x0 + x1) * 0.5
    let midY: CGFloat = reduced ? 0 : CGFloat(sin(now * 2.2) * 1.1)

    // Luminous curved silk thread
    ctx.saveGState()
    ctx.setAlpha(alpha)
    ctx.setShadow(
      offset: .zero,
      blur: 6,
      color: NSColor(red: 0.69, green: 0.89, blue: 1.0, alpha: 0.65).cgColor
    )
    let threadPath = CGMutablePath()
    threadPath.move(to: CGPoint(x: x0, y: 0))
    threadPath.addQuadCurve(to: CGPoint(x: x1, y: 0), control: CGPoint(x: midX, y: midY))
    ctx.addPath(threadPath)
    ctx.setLineWidth(1.15)
    ctx.setLineCap(.round)
    ctx.replacePathWithStrokedPath()
    ctx.clip()

    let threadColors = [
      NSColor(red: 0.81, green: 0.93, blue: 1.0, alpha: 0.32).cgColor,
      NSColor(red: 0.91, green: 0.97, blue: 1.0, alpha: 0.56 + 0.20 * breath).cgColor,
      NSColor(red: 0.81, green: 0.93, blue: 1.0, alpha: 0.72).cgColor,
    ]
    if let tg = CGGradient(
      colorsSpace: HUDRenderCache.deviceRGB,
      colors: threadColors as CFArray,
      locations: [0.0, 0.5, 1.0]
    ) {
      ctx.drawLinearGradient(
        tg,
        start: CGPoint(x: x0, y: 0),
        end: CGPoint(x: x1, y: 0),
        options: [.drawsBeforeStartLocation, .drawsAfterEndLocation]
      )
    }
    ctx.restoreGState()

    // Drifting photon bead flowing left -> right along the quadratic curve
    let pulseU: CGFloat =
      reduced ? 0.5 : CGFloat((now * 0.65).truncatingRemainder(dividingBy: 1.0))
    let clampedU = pulseU < 0 ? pulseU + 1.0 : pulseU
    let bx = SilkSplitGeometry.lerp(x0, x1, clampedU)
    let by = 2.0 * (1.0 - clampedU) * clampedU * midY
    let beadAlpha = CGFloat(sin(Double(clampedU) * .pi)) * 0.92 * alpha
    if beadAlpha > 0.02 {
      ctx.saveGState()
      ctx.setShadow(
        offset: .zero,
        blur: 5,
        color: NSColor(red: 0.76, green: 0.94, blue: 1.0, alpha: 0.75 * beadAlpha).cgColor
      )
      ctx.setFillColor(NSColor(red: 0.97, green: 0.99, blue: 1.0, alpha: beadAlpha).cgColor)
      let br: CGFloat = 1.45
      ctx.fillEllipse(in: CGRect(x: bx - br, y: by - br, width: br * 2, height: br * 2))
      ctx.restoreGState()
    }
  }

  /// Continuous silk strands stretching cleanly through the narrowing gooey liquid neck during split,
  /// retracting ahead of the copy glyph into the neck inlet so silk never crosses behind the icon.
  private func drawStretchedBridgeSilk(
    kin: SilkSplitGeometry, now: TimeInterval, alpha: CGFloat, ctx: CGContext
  ) {
    guard alpha > 0.01 else { return }
    let r = SilkSplitGeometry.radius
    let x0 = kin.aL - r + 14.0
    let retract = max(0, min(1, kin.progress / 0.34))
    let inletX = min(kin.aR - r + 2.0, kin.rightCenterX - 15.0)
    let x1 = SilkSplitGeometry.lerp(kin.bR + r - 14.0, inletX, retract)
    guard x1 > x0 + 8 else { return }
    let xm = (kin.bL + kin.aR) * 0.5
    let neckTight = max(0.08, min(1.0, kin.neckY / r))
    let steps = 60

    struct BridgeStrand {
      let amp: Double
      let freq: Double
      let speed: Double
      let phase: Double
      let width: CGFloat
      let color: NSColor
    }

    let strands: [BridgeStrand] = [
      BridgeStrand(
        amp: 7.5, freq: 8.5, speed: -6.5, phase: 1.2, width: 1.0,
        color: NSColor(red: 0.66, green: 0.88, blue: 1.0, alpha: 0.38 * alpha)),
      BridgeStrand(
        amp: 9.2, freq: 10.0, speed: 7.5, phase: 2.8, width: 1.25,
        color: NSColor(red: 0.80, green: 0.93, blue: 1.0, alpha: 0.58 * alpha)),
      BridgeStrand(
        amp: 6.8, freq: 7.6, speed: -8.0, phase: 0.0, width: 1.65,
        color: NSColor(red: 0.97, green: 0.99, blue: 1.0, alpha: 0.90 * alpha)),
    ]

    for s in strands {
      ctx.saveGState()
      ctx.beginPath()
      for i in 0...steps {
        let u = Double(i) / Double(steps)
        let x = SilkSplitGeometry.lerp(x0, x1, CGFloat(u))
        let edgeWin = sin(u * .pi)
        let neckDist = min(1.0, abs(x - xm) / 22.0)
        let neckPinch = Double(SilkSplitGeometry.lerp(neckTight * 0.45, 1.0, neckDist))
        let amp = s.amp * edgeWin * neckPinch * Double(1.0 - kin.progress * 0.68)
        let y = sin(u * s.freq + now * s.speed + s.phase) * amp
        let pt = CGPoint(x: x, y: CGFloat(y))
        if i == 0 { ctx.move(to: pt) } else { ctx.addLine(to: pt) }
      }
      ctx.setStrokeColor(s.color.cgColor)
      ctx.setLineWidth(s.width)
      ctx.setLineCap(.round)
      ctx.setLineJoin(.round)
      ctx.strokePath()
      ctx.restoreGState()
    }
  }

  private func drawMergedSilkBridge(
    kin: SilkSplitGeometry, now: TimeInterval, isReverse: Bool, ctx: CGContext
  ) {
    let r = SilkSplitGeometry.radius
    let x0 = min(kin.aL, kin.aR) - r
    let x1 = max(kin.bL, kin.bR) + r
    let path = SilkSplitGeometry.mergedPath(
      aL: kin.aL, bL: kin.bL, aR: kin.aR, bR: kin.bR, neckY: kin.neckY)

    // 1. Soft harmonic silk ambient halo strictly outside the liquid bridge
    ctx.saveGState()
    ctx.addRect(CGRect(x: x0 - 34, y: -r - 34, width: (x1 - x0) + 68, height: r * 2 + 68))
    ctx.addPath(path)
    ctx.clip(using: .evenOdd)
    ctx.setShadow(
      offset: .zero,
      blur: 16,
      color: NSColor(red: 0.69, green: 0.89, blue: 1.0, alpha: 0.15).cgColor
    )
    ctx.setFillColor(NSColor.black.cgColor)
    ctx.addPath(path)
    ctx.fillPath()
    ctx.restoreGState()

    // 2. Soft lifted outer shadow strictly outside the liquid bridge
    ctx.saveGState()
    ctx.addRect(CGRect(x: x0 - 34, y: -r - 34, width: (x1 - x0) + 68, height: r * 2 + 68))
    ctx.addPath(path)
    ctx.clip(using: .evenOdd)
    ctx.setShadow(
      offset: CGSize(width: 0, height: -7),
      blur: 18,
      color: NSColor(white: 0.0, alpha: 0.29).cgColor
    )
    ctx.setFillColor(NSColor.black.cgColor)
    ctx.addPath(path)
    ctx.fillPath()
    ctx.restoreGState()

    // 3. Cohesive translucent Plan B glass body (unified silver-mist glass, zero harsh color jump)
    ctx.saveGState()
    ctx.addPath(path)
    ctx.clip()

    ctx.setFillColor(NSColor(red: 0.10, green: 0.12, blue: 0.16, alpha: 0.44).cgColor)
    ctx.fill(CGRect(x: x0 - 4, y: -r - 2, width: (x1 - x0) + 8, height: r * 2 + 4))

    if let vGrad = HUDRenderCache.airGlazeGrad {
      ctx.drawLinearGradient(
        vGrad,
        start: CGPoint(x: 0, y: r),
        end: CGPoint(x: 0, y: -r),
        options: []
      )
    }

    // Center harmonic cool mist glow
    let cx = (x0 + x1) * 0.5
    if let ig = HUDRenderCache.mergedMistGrad {
      ctx.drawRadialGradient(
        ig,
        startCenter: CGPoint(x: cx, y: 0),
        startRadius: 0,
        endCenter: CGPoint(x: cx, y: 0),
        endRadius: max(24, (x1 - x0) * 0.58),
        options: [.drawsBeforeStartLocation]
      )
    }

    // Top optical liquid meniscus refraction
    if let sGrad = HUDRenderCache.mergedSheenGrad {
      ctx.drawLinearGradient(
        sGrad,
        start: CGPoint(x: 0, y: r),
        end: CGPoint(x: 0, y: 0),
        options: []
      )
    }

    // Continuous silk strands pulling cleanly through the narrowing liquid neck
    let glyphIn = max(0, min(1, (kin.progress - 0.34) / 0.34))
    let bridgeAlpha: CGFloat =
      isReverse
      ? max(0, min(1, kin.progress / 0.55)) * 0.65
      : max(0, min(1, 1.0 - kin.progress / 0.62))
    drawStretchedBridgeSilk(kin: kin, now: now, alpha: bridgeAlpha, ctx: ctx)

    // Smoothly emerge the funneling left silk + right copy glyph inside the pulling pods
    if glyphIn > 0.01 {
      ctx.saveGState()
      ctx.translateBy(x: kin.leftCenterX, y: 0)
      drawLeftFunnelSilk(
        podWidth: kin.leftWidth,
        now: now,
        alpha: glyphIn * 0.90,
        hoverDismiss: false,
        ctx: ctx
      )
      ctx.restoreGState()

      drawDoubleCopyGlyph(
        center: CGPoint(x: kin.rightCenterX, y: 0),
        scale: 1.08,
        color: NSColor(red: 0.96, green: 0.98, blue: 1.0, alpha: 0.86 * glyphIn),
        glowColor: nil,
        ctx: ctx
      )
    }

    ctx.restoreGState()

    // 4. Unified silver-ice vertical Fresnel rim
    ctx.saveGState()
    ctx.addPath(path)
    ctx.setLineWidth(0.98)
    ctx.replacePathWithStrokedPath()
    ctx.clip()
    if let rGrad = HUDRenderCache.mergedRimGrad {
      ctx.drawLinearGradient(
        rGrad,
        start: CGPoint(x: 0, y: r),
        end: CGPoint(x: 0, y: -r),
        options: []
      )
    }
    ctx.restoreGState()
  }

  /// Paints a feather-light single-layer optical lens pod with strictly outside-clipped shadow & halo.
  private func paintAiryLensPod(
    path: CGPath,
    x0: CGFloat,
    x1: CGFloat,
    baseVeil: NSColor,
    topGlaze: NSColor,
    botGlaze: NSColor,
    innerGlow: NSColor?,
    innerGlowCenterX: CGFloat,
    rimTop: NSColor,
    rimMid: NSColor,
    rimBot: NSColor,
    rimWidth: CGFloat,
    meniscusAlpha: CGFloat,
    haloColor: NSColor?,
    shadowAlpha: CGFloat,
    sweepPhase: CGFloat?,
    sweepColor: NSColor,
    ctx: CGContext
  ) {
    let r = SilkSplitGeometry.radius
    let outerBounds = CGRect(x: x0 - 34, y: -r - 34, width: (x1 - x0) + 68, height: r * 2 + 68)

    // 1. Optional ambient outer halo strictly outside pod perimeter
    if let haloColor {
      ctx.saveGState()
      ctx.addRect(outerBounds)
      ctx.addPath(path)
      ctx.clip(using: .evenOdd)
      ctx.setShadow(offset: .zero, blur: 15, color: haloColor.cgColor)
      ctx.setFillColor(NSColor.black.cgColor)
      ctx.addPath(path)
      ctx.fillPath()
      ctx.restoreGState()
    }

    // 2. Soft lifted outer shadow strictly outside pod perimeter
    ctx.saveGState()
    ctx.addRect(outerBounds)
    ctx.addPath(path)
    ctx.clip(using: .evenOdd)
    ctx.setShadow(
      offset: CGSize(width: 0, height: -7),
      blur: 18,
      color: NSColor(white: 0.0, alpha: shadowAlpha).cgColor
    )
    ctx.setFillColor(NSColor.black.cgColor)
    ctx.addPath(path)
    ctx.fillPath()
    ctx.restoreGState()

    // 3. Sheer single-layer translucent optical interior
    ctx.saveGState()
    ctx.addPath(path)
    ctx.clip()

    ctx.setFillColor(baseVeil.cgColor)
    ctx.fill(CGRect(x: x0 - 4, y: -r - 2, width: (x1 - x0) + 8, height: r * 2 + 4))

    if let bodyGrad = CGGradient(
      colorsSpace: HUDRenderCache.deviceRGB,
      colors: [topGlaze.cgColor, botGlaze.cgColor] as CFArray,
      locations: [0.0, 1.0]
    ) {
      ctx.drawLinearGradient(
        bodyGrad,
        start: CGPoint(x: 0, y: r),
        end: CGPoint(x: 0, y: -r),
        options: []
      )
    }

    if let innerGlow {
      let glowColors = [innerGlow.cgColor, innerGlow.withAlphaComponent(0).cgColor]
      if let ig = CGGradient(
        colorsSpace: HUDRenderCache.deviceRGB,
        colors: glowColors as CFArray,
        locations: [0.0, 1.0]
      ) {
        ctx.drawRadialGradient(
          ig,
          startCenter: CGPoint(x: innerGlowCenterX, y: 0),
          startRadius: 0,
          endCenter: CGPoint(x: innerGlowCenterX, y: 0),
          endRadius: max(24, (x1 - x0) * 0.62),
          options: [.drawsBeforeStartLocation]
        )
      }
    }

    if meniscusAlpha > 0 {
      let sheenColors = [
        NSColor(white: 1.0, alpha: meniscusAlpha).cgColor,
        NSColor(white: 1.0, alpha: meniscusAlpha * 0.16).cgColor,
        NSColor(white: 1.0, alpha: 0.0).cgColor,
      ]
      if let sGrad = CGGradient(
        colorsSpace: HUDRenderCache.deviceRGB,
        colors: sheenColors as CFArray,
        locations: [0.0, 0.55, 1.0]
      ) {
        ctx.drawLinearGradient(
          sGrad,
          start: CGPoint(x: 0, y: r),
          end: CGPoint(x: 0, y: r * 0.12),
          options: []
        )
      }
    }

    if let sp = sweepPhase {
      let sx = SilkSplitGeometry.lerp(x0 - 22, x1 + 22, sp)
      let sweepColors = [
        sweepColor.withAlphaComponent(0).cgColor,
        sweepColor.cgColor,
        sweepColor.withAlphaComponent(0).cgColor,
      ]
      if let swGrad = CGGradient(
        colorsSpace: HUDRenderCache.deviceRGB,
        colors: sweepColors as CFArray,
        locations: [0.0, 0.5, 1.0]
      ) {
        ctx.drawLinearGradient(
          swGrad,
          start: CGPoint(x: sx - 16, y: r),
          end: CGPoint(x: sx + 16, y: -r),
          options: []
        )
      }
    }
    ctx.restoreGState()

    // 4. Razor-sharp Fresnel specular contour rim
    ctx.saveGState()
    ctx.addPath(path)
    ctx.setLineWidth(rimWidth)
    ctx.replacePathWithStrokedPath()
    ctx.clip()
    if let rimGrad = CGGradient(
      colorsSpace: HUDRenderCache.deviceRGB,
      colors: [rimTop.cgColor, rimMid.cgColor, rimBot.cgColor] as CFArray,
      locations: [0.0, 0.48, 1.0]
    ) {
      ctx.drawLinearGradient(
        rimGrad,
        start: CGPoint(x: 0, y: r),
        end: CGPoint(x: 0, y: -r),
        options: []
      )
    }
    ctx.restoreGState()
  }

  /// Plan B-4 left pod interior: 3 serene harmonic silk strands funneling gently into the right-edge
  /// luminous tether exit (zero square stop dot, zero equalizer ticks); hover cleanly reveals ×.
  private func drawLeftFunnelSilk(
    podWidth: CGFloat,
    now: TimeInterval,
    alpha: CGFloat,
    hoverDismiss: Bool,
    ctx: CGContext
  ) {
    ctx.saveGState()
    if hoverDismiss {
      let r: CGFloat = 4.1
      ctx.setStrokeColor(NSColor(red: 1.0, green: 0.70, blue: 0.67, alpha: 0.95 * alpha).cgColor)
      ctx.setLineWidth(1.45)
      ctx.setLineCap(.round)
      ctx.move(to: CGPoint(x: -r, y: -r))
      ctx.addLine(to: CGPoint(x: r, y: r))
      ctx.move(to: CGPoint(x: r, y: -r))
      ctx.addLine(to: CGPoint(x: -r, y: r))
      ctx.strokePath()
      ctx.restoreGState()
      return
    }

    let xStart = -podWidth * 0.5 + 13.0
    let xEnd = podWidth * 0.5 - 2.0
    let steps = 40

    struct FunnelStrand {
      let amp: Double
      let phase: Double
      let speed: Double
      let width: CGFloat
      let color: NSColor
    }

    let strands: [FunnelStrand] = [
      FunnelStrand(
        amp: 4.4, phase: 0.4, speed: 1.1, width: 0.95,
        color: NSColor(red: 0.64, green: 0.86, blue: 1.0, alpha: 0.30 * alpha)),
      FunnelStrand(
        amp: 5.4, phase: 2.4, speed: -1.3, width: 1.15,
        color: NSColor(red: 0.76, green: 0.92, blue: 1.0, alpha: 0.48 * alpha)),
      FunnelStrand(
        amp: 3.4, phase: 4.1, speed: 0.9, width: 1.40,
        color: NSColor(red: 0.94, green: 0.97, blue: 1.0, alpha: 0.78 * alpha)),
    ]

    let funnelLUT = HUDRenderCache.funnelWindowLUT
    for s in strands {
      ctx.beginPath()
      for i in 0...steps {
        let u = Double(i) / Double(steps)
        let x = SilkSplitGeometry.lerp(xStart, xEnd, CGFloat(u))
        let funnel = funnelLUT[i]
        let y = sin(u * 5.8 - now * s.speed + s.phase) * s.amp * funnel
        let pt = CGPoint(x: x, y: CGFloat(y))
        if i == 0 { ctx.move(to: pt) } else { ctx.addLine(to: pt) }
      }
      ctx.setStrokeColor(s.color.cgColor)
      ctx.setLineWidth(s.width)
      ctx.setLineCap(.round)
      ctx.setLineJoin(.round)
      ctx.strokePath()
    }
    ctx.restoreGState()
  }

  /// Post-reverse-merge airy platinum completion inside the contracting unified capsule (114 -> 92pt).
  private func drawPostMergeCompletion(elapsed: TimeInterval, ctx: CGContext) {
    let r = SilkSplitGeometry.radius
    let shrinkP = SilkSplitGeometry.easeInOutCubic(CGFloat(min(1.0, elapsed / 0.22)))
    let w = SilkSplitGeometry.lerp(SilkSplitGeometry.startUnifiedWidth, 92, shrinkP)
    let pillRect = CGRect(x: -w * 0.5, y: -r, width: w, height: r * 2)
    let path = CGPath(roundedRect: pillRect, cornerWidth: r, cornerHeight: r, transform: nil)

    paintAiryLensPod(
      path: path,
      x0: pillRect.minX,
      x1: pillRect.maxX,
      baseVeil: NSColor(red: 0.10, green: 0.12, blue: 0.16, alpha: 0.44),
      topGlaze: NSColor(red: 0.95, green: 0.98, blue: 1.0, alpha: 0.16),
      botGlaze: NSColor(red: 0.71, green: 0.89, blue: 1.0, alpha: 0.05),
      innerGlow: NSColor(red: 0.86, green: 0.95, blue: 1.0, alpha: 0.12),
      innerGlowCenterX: 0,
      rimTop: NSColor(white: 1.0, alpha: 0.72),
      rimMid: NSColor(red: 0.85, green: 0.94, blue: 1.0, alpha: 0.22),
      rimBot: NSColor(white: 1.0, alpha: 0.30),
      rimWidth: 1.0,
      meniscusAlpha: 0.24,
      haloColor: elapsed < 0.32
        ? NSColor(red: 0.83, green: 0.94, blue: 1.0, alpha: 0.24)
        : nil,
      shadowAlpha: 0.29,
      sweepPhase: nil,
      sweepColor: .clear,
      ctx: ctx
    )

    // Contracting platinum hairline + crisp checkmark
    let p = min(1.0, max(0.0, elapsed / 0.30))
    let eased = 1.0 - pow(1.0 - p, 2.3)

    let lineProgress = min(1.0, p / 0.42)
    let lineEased = 1.0 - pow(1.0 - lineProgress, 2.2)
    let half = max(1.5, CGFloat(1.0 - lineEased) * (w * 0.32))
    let lineAlpha = max(0.0, 0.92 * (1.0 - lineEased))
    if lineAlpha > 0.02 {
      ctx.saveGState()
      ctx.setStrokeColor(NSColor(red: 0.96, green: 0.98, blue: 1.0, alpha: lineAlpha).cgColor)
      ctx.setLineWidth(1.35)
      ctx.setLineCap(.round)
      ctx.move(to: CGPoint(x: -half, y: 0))
      ctx.addLine(to: CGPoint(x: half, y: 0))
      ctx.strokePath()
      ctx.restoreGState()
    }

    if eased > 0.24 {
      let checkAlpha = min(1.0, (eased - 0.24) / 0.36)
      ctx.saveGState()
      ctx.setStrokeColor(
        NSColor(red: 0.97, green: 0.99, blue: 1.0, alpha: checkAlpha * 0.98).cgColor)
      ctx.setLineWidth(1.9)
      ctx.setLineCap(.round)
      ctx.setLineJoin(.round)
      ctx.move(to: CGPoint(x: -5.4, y: -0.3))
      ctx.addLine(to: CGPoint(x: -1.4, y: -4.4))
      ctx.addLine(to: CGPoint(x: 6.0, y: 4.1))
      ctx.strokePath()
      ctx.restoreGState()
    }
  }

  /// Delicate double-page silk copy vector icon (non-flipped AppKit coordinates: +Y is UP).
  private func drawDoubleCopyGlyph(
    center: CGPoint, scale s: CGFloat, color: NSColor, glowColor: NSColor?, ctx: CGContext
  ) {
    ctx.saveGState()
    if let glowColor {
      ctx.setShadow(offset: .zero, blur: 7, color: glowColor.cgColor)
    }
    ctx.setStrokeColor(color.cgColor)
    ctx.setLineWidth(1.35)
    ctx.setLineCap(.round)
    ctx.setLineJoin(.round)

    // Back sheet (upper-left offset)
    ctx.beginPath()
    ctx.move(to: CGPoint(x: center.x - 1.1 * s, y: center.y + 5.2 * s))
    ctx.addLine(to: CGPoint(x: center.x - 3.9 * s, y: center.y + 5.2 * s))
    ctx.addQuadCurve(
      to: CGPoint(x: center.x - 5.3 * s, y: center.y + 3.8 * s),
      control: CGPoint(x: center.x - 5.3 * s, y: center.y + 5.2 * s)
    )
    ctx.addLine(to: CGPoint(x: center.x - 5.3 * s, y: center.y - 2.0 * s))
    ctx.addQuadCurve(
      to: CGPoint(x: center.x - 4.1 * s, y: center.y - 3.2 * s),
      control: CGPoint(x: center.x - 5.3 * s, y: center.y - 3.2 * s)
    )
    ctx.strokePath()

    // Front sheet (lower-right foreground page)
    let frontRect = CGRect(
      x: center.x - 2.0 * s,
      y: center.y - 5.6 * s,
      width: 7.3 * s,
      height: 8.0 * s
    )
    let frontPath = CGPath(
      roundedRect: frontRect, cornerWidth: 2.0 * s, cornerHeight: 2.0 * s, transform: nil)
    ctx.addPath(frontPath)
    ctx.strokePath()
    ctx.restoreGState()
  }
}

// MARK: - Single-Layer Airy 42pt Optical Glass Canvas (Listening / Finalizing / Done / Notice)
@MainActor
private final class AiryOpticalCanvasView: NSView {
  var providerState: () -> CapsuleVisualState = { CapsuleVisualState() }
  var fixedTime: TimeInterval?
  var phaseEnteredAt: TimeInterval = Date.timeIntervalSinceReferenceDate
  var hasLiveBackdropBlur: Bool = false

  /// Reusable scratch point buffers (5 strands x 69 vertices) — zero per-frame array allocations.
  private var scratchCurves: [[CGPoint]] = Array(
    repeating: Array(repeating: .zero, count: 69),
    count: 5
  )

  override var isFlipped: Bool { false }

  override func draw(_ dirtyRect: NSRect) {
    guard let ctx = NSGraphicsContext.current?.cgContext else { return }
    let rect = bounds
    let radius = rect.height / 2
    let state = providerState()
    let t = fixedTime ?? Date.timeIntervalSinceReferenceDate
    let elapsed = max(0, t - phaseEnteredAt)

    // 1. Single-layer airy frosted glass glaze (no heavy dark double-bezel!)
    ctx.saveGState()
    let outerPath = CGPath(
      roundedRect: rect, cornerWidth: radius, cornerHeight: radius, transform: nil)
    ctx.addPath(outerPath)
    ctx.clip()

    // Whisper-light cool tint letting NSVisualEffectView frost shine naturally on macOS
    let veilAlpha: CGFloat = hasLiveBackdropBlur ? 0.18 : 0.44
    ctx.setFillColor(NSColor(red: 0.09, green: 0.11, blue: 0.15, alpha: veilAlpha).cgColor)
    ctx.fill(rect)

    if let glazeGrad = HUDRenderCache.airGlazeGrad {
      ctx.drawLinearGradient(
        glazeGrad,
        start: CGPoint(x: rect.midX, y: rect.maxY),
        end: CGPoint(x: rect.midX, y: rect.minY),
        options: []
      )
    }

    // Delicate top optical liquid meniscus catchlight
    let sheenH = rect.height * 0.48
    let sheenRect = CGRect(x: rect.minX, y: rect.maxY - sheenH, width: rect.width, height: sheenH)
    if let sheenGrad = HUDRenderCache.airSheenGrad {
      ctx.drawLinearGradient(
        sheenGrad,
        start: CGPoint(x: rect.midX, y: sheenRect.maxY),
        end: CGPoint(x: rect.midX, y: sheenRect.minY),
        options: []
      )
    }

    // 2. Phase-specific precision vector rendering directly inside the airy optical lens
    switch state.phase {
    case .notice(let signal):
      drawNoticeStage(signal: signal, in: rect, elapsed: elapsed, ctx: ctx)
    case .empty:
      drawEmptySettle(in: rect, elapsed: elapsed, ctx: ctx)
    case .finalizing, .delivering:
      drawFinalizingPulse(state: state, in: rect, time: t, ctx: ctx)
    case .feedback:
      drawAchromaticCompletion(in: rect, elapsed: elapsed, ctx: ctx)
    default:
      drawAiryListening(state: state, in: rect, time: t, ctx: ctx)
    }

    ctx.restoreGState()

    // 3. Crisp 0.95pt Fresnel optical specular rim
    drawFresnelRim(state: state, in: rect, radius: radius, ctx: ctx)
  }

  private func drawFresnelRim(
    state: CapsuleVisualState, in rect: NSRect, radius: CGFloat, ctx: CGContext
  ) {
    let insetRect = rect.insetBy(dx: 0.475, dy: 0.475)
    let r = max(0, radius - 0.475)
    let strokePath = CGPath(roundedRect: insetRect, cornerWidth: r, cornerHeight: r, transform: nil)

    ctx.saveGState()
    ctx.addPath(strokePath)
    ctx.setLineWidth(0.95)
    ctx.replacePathWithStrokedPath()
    ctx.clip()

    let rimGrad: CGGradient?
    if case .notice(let signal) = state.phase {
      rimGrad = signal.isSetupRequired ? HUDRenderCache.rimSetupGrad : HUDRenderCache.rimErrorGrad
    } else if state.handsFree && state.phase == .listening {
      rimGrad = HUDRenderCache.rimHandsFreeGrad
    } else if state.phase == .finalizing || state.phase == .delivering {
      rimGrad = HUDRenderCache.rimFinalizingGrad
    } else {
      rimGrad = HUDRenderCache.rimDefaultGrad
    }

    if let rimGrad {
      ctx.drawLinearGradient(
        rimGrad,
        start: CGPoint(x: rect.midX, y: rect.maxY),
        end: CGPoint(x: rect.midX, y: rect.minY),
        options: []
      )
    }
    ctx.restoreGState()
  }

  // MARK: - Plan B Harmonic Veil Listening (5 Coherent Silk Strands, Zero Dot, Zero Box)
  private func drawAiryListening(
    state: CapsuleVisualState, in rect: NSRect, time: TimeInterval, ctx: CGContext
  ) {
    let midY = rect.midY
    let clamped = min(1.0, max(0.0, state.level))
    let idleBreath = 0.12 + 0.05 * sin(time * 2.1)
    let env = max(idleBreath, pow(clamped, 0.72))
    let hf = state.handsFree

    // Volumetric optical inner glow (cryo silver-ice for PTT, soft rose-quartz silk for hands-free)
    let glowR = rect.width * 0.52
    let glowCenter = CGPoint(x: rect.midX, y: midY)
    let glowStart: NSColor =
      hf
      ? NSColor(red: 0.97, green: 0.56, blue: 0.53, alpha: 0.12 + env * 0.14)
      : NSColor(red: 0.69, green: 0.89, blue: 1.0, alpha: 0.09 + env * 0.14)
    if let radial = CGGradient(
      colorsSpace: HUDRenderCache.deviceRGB,
      colors: [glowStart.cgColor, glowStart.withAlphaComponent(0).cgColor] as CFArray,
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

    // Full-span 5-strand coherent translucent harmonic silk filling the 126x42pt glass chamber
    let pad: CGFloat = 9.0
    let x0 = rect.minX + pad
    let span = max(48.0, rect.width - pad * 2.0)
    let steps = 68

    struct HarmonicStrand {
      let freq: Double
      let speed: Double
      let phase: Double
      let scale: Double
      let lineWidth: CGFloat
      let color: NSColor
      let glow: Bool
    }

    let strands: [HarmonicStrand] = [
      HarmonicStrand(
        freq: 6.4, speed: 5.4, phase: 0.4, scale: 0.64, lineWidth: 1.0,
        color: hf
          ? NSColor(red: 0.93, green: 0.56, blue: 0.54, alpha: 0.28)
          : NSColor(red: 0.58, green: 0.84, blue: 0.99, alpha: 0.26),
        glow: false),
      HarmonicStrand(
        freq: 8.2, speed: -6.8, phase: 1.8, scale: 0.80, lineWidth: 1.2,
        color: hf
          ? NSColor(red: 0.97, green: 0.65, blue: 0.62, alpha: 0.46)
          : NSColor(red: 0.67, green: 0.88, blue: 1.0, alpha: 0.44),
        glow: false),
      HarmonicStrand(
        freq: 10.4, speed: 7.9, phase: 3.1, scale: 0.90, lineWidth: 1.4,
        color: hf
          ? NSColor(red: 1.0, green: 0.78, blue: 0.75, alpha: 0.62)
          : NSColor(red: 0.81, green: 0.93, blue: 1.0, alpha: 0.60),
        glow: false),
      HarmonicStrand(
        freq: 12.2, speed: -8.6, phase: 4.5, scale: 0.72, lineWidth: 1.15,
        color: hf
          ? NSColor(red: 1.0, green: 0.58, blue: 0.55, alpha: 0.52)
          : NSColor(red: 0.63, green: 0.87, blue: 1.0, alpha: 0.48),
        glow: false),
      HarmonicStrand(
        freq: 9.0, speed: 9.2, phase: 0.0, scale: 1.0, lineWidth: 1.95,
        color: hf
          ? NSColor(red: 1.0, green: 0.93, blue: 0.91, alpha: 0.97)
          : NSColor(red: 0.97, green: 0.99, blue: 1.0, alpha: 0.97),
        glow: true),
    ]

    let winLUT = HUDRenderCache.listeningWindowLUT
    let baseAmp = 2.6 + env * 15.8
    for (sIdx, s) in strands.enumerated() {
      let sScale = baseAmp * s.scale
      let t1 = time * s.speed
      let t2 = time * (s.speed * 0.58)
      let f2 = s.freq * 1.6
      for i in 0...steps {
        let u = Double(i) / Double(steps)
        let amp = sScale * winLUT[i]
        let dy =
          (sin(u * s.freq - t1 + s.phase) * 0.72
            + sin(u * f2 + t2 - s.phase) * 0.28) * amp
        scratchCurves[sIdx][i] = CGPoint(x: x0 + CGFloat(u) * span, y: midY + CGFloat(dy))
      }
    }

    // Gossamer optical silk veil between main strand (4) and upper harmonic strand (2)
    ctx.saveGState()
    ctx.beginPath()
    for (idx, pt) in scratchCurves[4].enumerated() {
      if idx == 0 { ctx.move(to: pt) } else { ctx.addLine(to: pt) }
    }
    for pt in scratchCurves[2].reversed() {
      ctx.addLine(to: pt)
    }
    ctx.closePath()
    let veilColor: NSColor =
      hf
      ? NSColor(red: 0.96, green: 0.56, blue: 0.53, alpha: 0.14 + env * 0.17)
      : NSColor(red: 0.69, green: 0.89, blue: 1.0, alpha: 0.12 + env * 0.16)
    ctx.setFillColor(veilColor.cgColor)
    ctx.fillPath()
    ctx.restoreGState()

    for (idx, s) in strands.enumerated() {
      let glowColor: NSColor? =
        s.glow
        ? (hf
          ? NSColor(red: 1.0, green: 0.66, blue: 0.62, alpha: 0.58)
          : NSColor(red: 0.67, green: 0.89, blue: 1.0, alpha: 0.58))
        : nil
      strokePolyline(
        scratchCurves[idx],
        color: s.color,
        lineWidth: s.lineWidth,
        glowColor: glowColor,
        ctx: ctx
      )
    }
  }

  private func strokePolyline(
    _ points: [CGPoint], color: NSColor, lineWidth: CGFloat, glowColor: NSColor?, ctx: CGContext
  ) {
    guard let first = points.first else { return }
    ctx.saveGState()
    if let glowColor {
      ctx.setShadow(offset: .zero, blur: 8, color: glowColor.cgColor)
    }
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

  // MARK: - Finalizing Silk Convergence (3 Coherent Strands Calming Toward Center, Zero Right Box)
  private func drawFinalizingPulse(
    state: CapsuleVisualState, in rect: NSRect, time: TimeInterval, ctx: CGContext
  ) {
    let midY = rect.midY
    let pad: CGFloat = 14.0
    let x0 = rect.minX + pad
    let span = max(36.0, rect.width - pad * 2.0)
    let centerU = (sin(time * 4.2) + 1.0) * 0.5
    let steps = 54

    struct FinalizingLayer {
      let offset: Double
      let amp: Double
      let lineWidth: CGFloat
      let speed: Double
      let color: NSColor
    }

    let layers: [FinalizingLayer] = [
      FinalizingLayer(
        offset: -0.18, amp: 4.5, lineWidth: 1.0, speed: -7.5,
        color: NSColor(red: 0.64, green: 0.87, blue: 1.0, alpha: 0.34)),
      FinalizingLayer(
        offset: 0.16, amp: 5.8, lineWidth: 1.25, speed: 9.2,
        color: NSColor(red: 0.77, green: 0.93, blue: 1.0, alpha: 0.54)),
      FinalizingLayer(
        offset: 0.0, amp: 7.4, lineWidth: 1.75, speed: -10.5,
        color: NSColor(red: 0.97, green: 0.99, blue: 1.0, alpha: 0.94)),
    ]

    let finLUT = HUDRenderCache.finalizingWindowLUT
    for layer in layers {
      ctx.saveGState()
      ctx.beginPath()
      let focusU = max(0.12, min(0.88, centerU + layer.offset))
      for i in 0...steps {
        let u = Double(i) / Double(steps)
        let win = finLUT[i]
        let dist = (u - focusU) * 3.6
        let dy = sin(u * 15.0 + time * layer.speed) * layer.amp * exp(-dist * dist) * win
        let pt = CGPoint(x: x0 + CGFloat(u) * span, y: midY + CGFloat(dy))
        if i == 0 { ctx.move(to: pt) } else { ctx.addLine(to: pt) }
      }
      ctx.setStrokeColor(layer.color.cgColor)
      ctx.setLineWidth(layer.lineWidth)
      ctx.setLineCap(.round)
      ctx.setLineJoin(.round)
      ctx.strokePath()
      ctx.restoreGState()
    }
  }

  // MARK: - Pure Achromatic Completion Moment (Contracting Platinum Hairline + Bold Crisp ✓)
  private func drawAchromaticCompletion(in rect: NSRect, elapsed: TimeInterval, ctx: CGContext) {
    let midY = rect.midY
    let p = min(1.0, max(0.0, elapsed / 0.34))
    let eased = 1.0 - pow(1.0 - p, 2.3)

    let lineProgress = min(1.0, p / 0.44)
    let lineEased = 1.0 - pow(1.0 - lineProgress, 2.2)
    let half = max(1.5, CGFloat(1.0 - lineEased) * (rect.width * 0.32))
    let lineAlpha = max(0.0, 0.92 * (1.0 - lineEased))
    if lineAlpha > 0.02 {
      ctx.saveGState()
      ctx.setStrokeColor(NSColor(red: 0.96, green: 0.98, blue: 1.0, alpha: lineAlpha).cgColor)
      ctx.setLineWidth(1.35)
      ctx.setLineCap(.round)
      ctx.move(to: CGPoint(x: rect.midX - half, y: midY))
      ctx.addLine(to: CGPoint(x: rect.midX + half, y: midY))
      ctx.strokePath()
      ctx.restoreGState()
    }

    if eased > 0.26 {
      let checkAlpha = min(1.0, (eased - 0.26) / 0.38)
      drawCheckmark(
        center: CGPoint(x: rect.midX, y: midY),
        scale: 1.06,
        color: NSColor(red: 0.97, green: 0.99, blue: 1.0, alpha: checkAlpha * 0.96),
        ctx: ctx
      )
    }
  }

  // MARK: - Calm Neutral Empty-Speech Settle (Zero Error, Cool Frosted-Silver —)
  private func drawEmptySettle(in rect: NSRect, elapsed: TimeInterval, ctx: CGContext) {
    let midY = rect.midY
    let p = min(1.0, max(0.0, elapsed / 0.26))
    let eased = 1.0 - pow(1.0 - p, 2.2)
    let halfWidth = CGFloat(16.0 - 8.0 * eased)
    let alpha = 0.72 - 0.14 * eased

    ctx.saveGState()
    ctx.setStrokeColor(NSColor(red: 0.84, green: 0.88, blue: 0.94, alpha: alpha).cgColor)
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
      ? NSColor(red: 0.88, green: 0.74, blue: 0.50, alpha: 0.80 + 0.20 * pulse)
      : NSColor(red: 0.88, green: 0.54, blue: 0.50, alpha: 0.80 + 0.20 * pulse)

    let glowCenter = CGPoint(x: rect.midX, y: midY)
    if let radial = CGGradient(
      colorsSpace: HUDRenderCache.deviceRGB,
      colors: [accent.withAlphaComponent(0.14).cgColor, accent.withAlphaComponent(0).cgColor]
        as CFArray,
      locations: [0.0, 1.0]
    ) {
      ctx.drawRadialGradient(
        radial,
        startCenter: glowCenter,
        startRadius: 0,
        endCenter: glowCenter,
        endRadius: rect.width * 0.42,
        options: [.drawsBeforeStartLocation]
      )
    }

    ctx.saveGState()
    ctx.setStrokeColor(accent.withAlphaComponent(0.32 + 0.18 * pulse).cgColor)
    ctx.setLineWidth(1.15)
    ctx.setLineCap(.round)
    ctx.move(to: CGPoint(x: rect.minX + 15, y: midY))
    ctx.addLine(to: CGPoint(x: rect.midX - 11, y: midY))
    ctx.move(to: CGPoint(x: rect.midX + 11, y: midY))
    ctx.addLine(to: CGPoint(x: rect.maxX - 15, y: midY))
    ctx.strokePath()

    if signal.isSetupRequired {
      ctx.setStrokeColor(accent.cgColor)
      ctx.setLineWidth(1.9)
      ctx.setLineCap(.round)
      ctx.move(to: CGPoint(x: rect.midX, y: midY + 4.8))
      ctx.addLine(to: CGPoint(x: rect.midX, y: midY - 0.8))
      ctx.strokePath()

      ctx.setFillColor(accent.cgColor)
      ctx.fillEllipse(in: CGRect(x: rect.midX - 1.15, y: midY - 5.1, width: 2.3, height: 2.3))
    } else {
      let r: CGFloat = 4.1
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
  private func drawCheckmark(center: CGPoint, scale: CGFloat, color: NSColor, ctx: CGContext) {
    ctx.saveGState()
    ctx.setStrokeColor(color.cgColor)
    ctx.setLineWidth(1.85)
    ctx.setLineCap(.round)
    ctx.setLineJoin(.round)
    ctx.move(to: CGPoint(x: center.x - 5.1 * scale, y: center.y - 0.3 * scale))
    ctx.addLine(to: CGPoint(x: center.x - 1.3 * scale, y: center.y - 4.2 * scale))
    ctx.addLine(to: CGPoint(x: center.x + 5.7 * scale, y: center.y + 3.9 * scale))
    ctx.strokePath()
    ctx.restoreGState()
  }
}
