import AppKit
import Testing

@testable import Murmur

@Suite("Plan 4B Frameless Whisper · Dot-Grammar Native HUD")
@MainActor
struct CapsuleVisualTests {
  @Test("Uniform 64×28 pt footprint across every phase, never steals focus, and stays zero-text")
  func uniformGeometryAndFocusIsolation() {
    let panel = CapsulePanel()
    #expect(!panel.canBecomeKey)
    #expect(!panel.canBecomeMain)
    #expect(!panel.hasShadow)

    let states: [CapsuleVisualState] = [
      CapsuleVisualState(phase: .idle),
      CapsuleVisualState(phase: .listening, handsFree: false, clipboardRoute: false),
      CapsuleVisualState(phase: .listening, handsFree: true, clipboardRoute: false),
      CapsuleVisualState(phase: .listening, handsFree: false, clipboardRoute: true),
      CapsuleVisualState(phase: .finalizing, handsFree: false, clipboardRoute: false),
      CapsuleVisualState(phase: .delivering, handsFree: false, clipboardRoute: false),
      CapsuleVisualState(phase: .awaitingCopy, handsFree: false, clipboardRoute: true),
      CapsuleVisualState(phase: .feedback(.cursor), handsFree: false, clipboardRoute: false),
      CapsuleVisualState(phase: .feedback(.clipboard), handsFree: false, clipboardRoute: true),
      CapsuleVisualState(phase: .empty),
      CapsuleVisualState(phase: .notice(.missingKey(.gemini))),
      CapsuleVisualState(phase: .notice(.error("连接超时"))),
    ]

    let expectedSize = CGSize(width: 64, height: 28)
    for state in states {
      #expect(state.pillSize == expectedSize)
    }

    // Applying every state to CapsulePanel never triggers window frame resize jitter.
    let initialFrameSize = panel.frame.size
    for state in states {
      panel.apply(state)
      #expect(panel.frame.size == initialFrameSize)
    }
  }

  @Test("Idle and notice states settle at 0 FPS without running a display timer")
  func staticStatesUseZeroFPS() {
    let view = OpticalCapsuleView()
    for phase: DictationPhase in [
      .idle,
      .notice(.missingKey(.gemini)),
      .notice(.error("连接超时")),
    ] {
      view.state = CapsuleVisualState(phase: phase)
      view.startAnimatingIfNeeded()
      #expect(view.currentAnimationInterval == nil)
    }
  }

  @Test("Plan 4B Dot-Grammar Native snapshots render cleanly with zero outer halo across all 8 phases")
  func dotGrammarNativeSnapshotsRender() throws {
    let view = OpticalCapsuleView()
    let states: [(String, CapsuleVisualState, TimeInterval, SplitHoverZone, Bool)] = [
      (
        "4b-01-ptt",
        CapsuleVisualState(phase: .listening, handsFree: false, clipboardRoute: false, level: 0.72),
        0.50,
        .none,
        false
      ),
      (
        "4b-02-handsfree",
        CapsuleVisualState(phase: .listening, handsFree: true, clipboardRoute: false, level: 0.65),
        0.50,
        .none,
        false
      ),
      (
        "4b-03-finalizing",
        CapsuleVisualState(phase: .finalizing, handsFree: false, clipboardRoute: false),
        0.40,
        .none,
        false
      ),
      (
        "4b-04-awaiting-copy",
        CapsuleVisualState(phase: .awaitingCopy, handsFree: false, clipboardRoute: true),
        0.30,
        .none,
        false
      ),
      (
        "4b-05-awaiting-hover-copy",
        CapsuleVisualState(phase: .awaitingCopy, handsFree: false, clipboardRoute: true),
        0.30,
        .copy,
        false
      ),
      (
        "4b-06-awaiting-hover-dismiss",
        CapsuleVisualState(phase: .awaitingCopy, handsFree: false, clipboardRoute: true),
        0.30,
        .dismiss,
        false
      ),
      (
        "4b-07-feedback-check",
        CapsuleVisualState(phase: .feedback(.cursor), handsFree: false, clipboardRoute: false),
        0.26,
        .none,
        false
      ),
      (
        "4b-08-empty-dash",
        CapsuleVisualState(phase: .empty),
        0.22,
        .none,
        false
      ),
      (
        "4b-09-setup-rings",
        CapsuleVisualState(phase: .notice(.missingKey(.gemini))),
        0.22,
        .none,
        false
      ),
      (
        "4b-10-error-slash",
        CapsuleVisualState(phase: .notice(.error("连接超时"))),
        0.22,
        .none,
        false
      ),
      (
        "4b-11-error-hover",
        CapsuleVisualState(phase: .notice(.error("连接超时"))),
        0.22,
        .none,
        true
      ),
    ]

    let exportDir = ProcessInfo.processInfo.environment["MURMUR_RENDER_PREVIEW"]
    if let exportDir, !exportDir.isEmpty {
      try FileManager.default.createDirectory(
        atPath: exportDir, withIntermediateDirectories: true)
    }

    for (name, state, elapsed, hover, hoverNotice) in states {
      let rep = try #require(
        view.renderSnapshot(
          state: state,
          time: 1.25,
          phaseElapsed: elapsed,
          hoverZone: hover,
          hoverNotice: hoverNotice
        ),
        "Failed to render \(name)"
      )
      #expect(rep.pixelsWide == 160)
      #expect(rep.pixelsHigh == 88)

      // Corner pixels must be completely transparent (zero outer glow / zero backdrop oval).
      let cornerAlpha = rep.colorAt(x: 4, y: 4)?.alphaComponent ?? 1
      let nearEdgeAlpha = rep.colorAt(x: 20, y: 8)?.alphaComponent ?? 1
      #expect(cornerAlpha == 0)
      #expect(nearEdgeAlpha == 0)

      let png = try #require(rep.representation(using: .png, properties: [:]))
      #expect(png.count > 200)

      if let exportDir, !exportDir.isEmpty {
        let path = (exportDir as NSString).appendingPathComponent("\(name).png")
        try png.write(to: URL(fileURLWithPath: path))
      }
    }
  }

  @Test("AwaitingCopy hit zones enforce 4pt neutral deadzone and strict down/up zone agreement")
  func awaitingCopyPointerZoneAgreement() {
    let view = OpticalCapsuleView(frame: NSRect(x: 0, y: 0, width: 80, height: 44))
    view.state = CapsuleVisualState(phase: .awaitingCopy, clipboardRoute: true)
    view.layoutSubtreeIfNeeded()

    var copyCount = 0
    var dismissCount = 0
    view.onConfirmPendingCopy = { copyCount += 1 }
    view.onDismissPendingCopy = { dismissCount += 1 }

    let zones = view.awaitingCopyHitRectsForTesting()
    #expect(zones.copy.minX - zones.dismiss.maxX >= 4.0)

    let copyPt = NSPoint(x: zones.copy.midX, y: zones.copy.midY)
    let dismissPt = NSPoint(x: zones.dismiss.midX, y: zones.dismiss.midY)
    let deadzonePt = NSPoint(x: (zones.dismiss.maxX + zones.copy.minX) * 0.5, y: zones.copy.midY)

    // 1. Cross-boundary slide (press on copy near boundary, release in deadzone or dismiss) -> NO-OP
    let copyNearEdge = NSPoint(x: zones.copy.minX + 1.0, y: zones.copy.midY)
    let dismissNearEdge = NSPoint(x: zones.dismiss.maxX - 1.0, y: zones.dismiss.midY)
    view.handlePointerDown(windowPoint: copyNearEdge)
    view.handlePointerUp(windowPoint: deadzonePt)
    #expect(copyCount == 0 && dismissCount == 0)

    view.handlePointerDown(windowPoint: dismissNearEdge)
    view.handlePointerUp(windowPoint: copyNearEdge)
    #expect(copyCount == 0 && dismissCount == 0)

    // 2. Press outside / deadzone and release inside -> NO-OP
    view.handlePointerDown(windowPoint: deadzonePt)
    view.handlePointerUp(windowPoint: copyNearEdge)
    #expect(copyCount == 0 && dismissCount == 0)

    // 3. Phase changes between down and up -> NO-OP
    view.handlePointerDown(windowPoint: copyPt)
    view.state = CapsuleVisualState(phase: .listening)
    view.state = CapsuleVisualState(phase: .awaitingCopy, clipboardRoute: true)
    view.handlePointerUp(windowPoint: copyPt)
    #expect(copyCount == 0 && dismissCount == 0)

    // 4. Same-zone down + up -> fires exact intended action
    view.handlePointerDown(windowPoint: copyPt)
    view.handlePointerUp(windowPoint: copyPt)
    #expect(copyCount == 1 && dismissCount == 0)

    view.handlePointerDown(windowPoint: dismissPt)
    view.handlePointerUp(windowPoint: dismissPt)
    #expect(copyCount == 1 && dismissCount == 1)
  }

  @Test("Listening parks timer at 0 FPS in silence, wakes on voice energy, and respects Reduce Motion & dt smoothing")
  func silenceParkingReduceMotionAndDtSmoothing() throws {
    let view = OpticalCapsuleView(frame: NSRect(x: 0, y: 0, width: 80, height: 44))
    view.reduceMotionOverrideForTesting = false

    // Pure silence (level == 0) during .listening settles immediately at 0 FPS
    view.state = CapsuleVisualState(phase: .listening, level: 0)
    #expect(view.currentAnimationInterval == nil)

    // Voice energy wakes the 60fps display timer
    view.updateLevel(0.6)
    let activeInterval = try #require(view.currentAnimationInterval)
    #expect(abs(activeInterval - (1.0 / 60.0)) < 0.001)

    // Toggling Reduce Motion ON stops timer immediately; toggling OFF restores it cleanly
    view.reduceMotionOverrideForTesting = true
    view.handleAccessibilityOptionsChanged()
    #expect(view.currentAnimationInterval == nil)

    view.reduceMotionOverrideForTesting = false
    view.handleAccessibilityOptionsChanged()
    #expect(view.currentAnimationInterval != nil)

    // Hidden panel never runs timer even with active audio level
    view.setPanelVisible(false)
    #expect(view.currentAnimationInterval == nil)
    view.updateLevel(0.8)
    #expect(view.currentAnimationInterval == nil)
    view.setPanelVisible(true)
    #expect(view.currentAnimationInterval != nil)
    view.stopAnimating()

    // Frame-rate independence: two 60Hz steps == one 30Hz step over identical wall-clock dt
    let step60a = OpticalCapsuleView.smoothedLevel(current: 0.0, target: 1.0, dt: 1.0 / 60.0)
    let step60b = OpticalCapsuleView.smoothedLevel(current: step60a, target: 1.0, dt: 1.0 / 60.0)
    let step30 = OpticalCapsuleView.smoothedLevel(current: 0.0, target: 1.0, dt: 1.0 / 30.0)
    #expect(abs(step60b - step30) < 1e-9)
  }

  @Test("Panel cancels pending dismiss immediately when transitioning back to an active phase")
  func panelCancelsPendingDismissOnActiveTransition() {
    let suite = "murmur.hud.test.\(UUID().uuidString)"
    let defaults = UserDefaults(suiteName: suite)!
    defer { defaults.removePersistentDomain(forName: suite) }

    let panel = CapsulePanel(defaults: defaults)
    panel.apply(CapsuleVisualState(phase: .feedback(.cursor)))
    // Even if hidden, dismiss is ignored; when shown, dismiss schedules and active apply cancels it.
    panel.dismiss(after: 0.4, duration: 0.15)
    #expect(!panel.hasPendingDismissForTesting)

    panel.present()
    panel.dismiss(after: 0.4, duration: 0.15)
    #expect(panel.hasPendingDismissForTesting)

    // Simulates rapid Fn re-press during the 95ms flash guard before present() fires again
    panel.apply(CapsuleVisualState(phase: .listening))
    #expect(!panel.hasPendingDismissForTesting)
    panel.hideImmediately()
  }
}
