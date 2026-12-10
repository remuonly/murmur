import AppKit
import Testing

@testable import Murmur

@Suite("Plan B Harmonic Veil & Plan B-4 Tethered Silk HUD")
@MainActor
struct CapsuleVisualTests {
  @Test("Harmonic Veil and Tethered Silk Split keep 42pt height, never steal focus, and stay zero-text")
  func stageMonitorGeometryAndFocusIsolation() {
    let panel = CapsulePanel()
    #expect(!panel.canBecomeKey)
    #expect(!panel.canBecomeMain)

    let ptt = CapsuleVisualState(phase: .listening, handsFree: false, clipboardRoute: false)
    let handsFree = CapsuleVisualState(phase: .listening, handsFree: true, clipboardRoute: false)
    let clipRoute = CapsuleVisualState(phase: .listening, handsFree: false, clipboardRoute: true)
    let finalizing = CapsuleVisualState(phase: .finalizing, handsFree: false, clipboardRoute: false)
    let finalizingClip = CapsuleVisualState(phase: .finalizing, handsFree: false, clipboardRoute: true)
    let awaitingCopy = CapsuleVisualState(phase: .awaitingCopy, handsFree: false, clipboardRoute: true)
    let feedbackCursor = CapsuleVisualState(
      phase: .feedback(.cursor), handsFree: false, clipboardRoute: false)
    let feedbackClipboard = CapsuleVisualState(
      phase: .feedback(.clipboard), handsFree: false, clipboardRoute: true)
    let empty = CapsuleVisualState(phase: .empty)
    let setup = CapsuleVisualState(phase: .notice(.missingKey(.gemini)))
    let error = CapsuleVisualState(phase: .notice(.error("连接超时")))

    // Zero trailing clipboard square during active listening/finalizing: identical sleek width.
    #expect(ptt.pillSize == CGSize(width: 126, height: 42))
    #expect(handsFree.pillSize == CGSize(width: 126, height: 42))
    #expect(clipRoute.pillSize == CGSize(width: 126, height: 42))
    #expect(finalizing.pillSize == CGSize(width: 114, height: 42))
    #expect(finalizingClip.pillSize == CGSize(width: 114, height: 42))
    #expect(awaitingCopy.pillSize == CGSize(width: 148, height: 42))
    #expect(feedbackCursor.pillSize == CGSize(width: 92, height: 42))
    #expect(feedbackClipboard.pillSize == CGSize(width: 148, height: 42))
    #expect(empty.pillSize == CGSize(width: 88, height: 42))
    #expect(setup.pillSize == CGSize(width: 96, height: 42))
    #expect(error.pillSize == CGSize(width: 96, height: 42))
  }

  @Test("Plan B Harmonic Veil & Plan B-4 Tethered Silk snapshots render cleanly across all phases")
  func stageMonitorAndAlchemySplitSnapshotsRender() throws {
    let view = OpticalCapsuleView()
    let states: [(String, CapsuleVisualState, TimeInterval, SplitHoverZone)] = [
      (
        "stage-01-ptt",
        CapsuleVisualState(phase: .listening, handsFree: false, clipboardRoute: false, level: 0.78),
        0.50,
        .none
      ),
      (
        "stage-02-handsfree",
        CapsuleVisualState(phase: .listening, handsFree: true, clipboardRoute: false, level: 0.68),
        0.50,
        .none
      ),
      (
        "stage-03-clipboard",
        CapsuleVisualState(phase: .listening, handsFree: true, clipboardRoute: true, level: 0.58),
        0.50,
        .none
      ),
      (
        "stage-04-finalizing",
        CapsuleVisualState(phase: .finalizing, handsFree: false, clipboardRoute: false),
        0.40,
        .none
      ),
      (
        "stage-05-done-cursor",
        CapsuleVisualState(phase: .feedback(.cursor), handsFree: false, clipboardRoute: false),
        0.26,
        .none
      ),
      (
        "stage-06-empty-settle",
        CapsuleVisualState(phase: .empty),
        0.18,
        .none
      ),
      (
        "stage-07-setup-needed",
        CapsuleVisualState(phase: .notice(.missingKey(.gemini))),
        0.22,
        .none
      ),
      (
        "stage-08-runtime-error",
        CapsuleVisualState(phase: .notice(.error("连接超时"))),
        0.22,
        .none
      ),
      (
        "stage-09-alchemy-bridge-mid",
        CapsuleVisualState(phase: .awaitingCopy, handsFree: false, clipboardRoute: true),
        0.28,
        .none
      ),
      (
        "stage-09b-alchemy-bridge-pinch",
        CapsuleVisualState(phase: .awaitingCopy, handsFree: false, clipboardRoute: true),
        0.33,
        .none
      ),
      (
        "stage-09c-alchemy-just-snapped",
        CapsuleVisualState(phase: .awaitingCopy, handsFree: false, clipboardRoute: true),
        0.36,
        .none
      ),
      (
        "stage-10-alchemy-settled",
        CapsuleVisualState(phase: .awaitingCopy, handsFree: false, clipboardRoute: true),
        0.85,
        .none
      ),
      (
        "stage-11-alchemy-hover-copy",
        CapsuleVisualState(phase: .awaitingCopy, handsFree: false, clipboardRoute: true),
        0.85,
        .copy
      ),
      (
        "stage-12-alchemy-hover-dismiss",
        CapsuleVisualState(phase: .awaitingCopy, handsFree: false, clipboardRoute: true),
        0.85,
        .dismiss
      ),
      (
        "stage-13-alchemy-reverse-merge",
        CapsuleVisualState(phase: .feedback(.clipboard), handsFree: false, clipboardRoute: true),
        0.17,
        .none
      ),
      (
        "stage-14-alchemy-copied-check",
        CapsuleVisualState(phase: .feedback(.clipboard), handsFree: false, clipboardRoute: true),
        0.62,
        .none
      ),
    ]

    let exportDir = ProcessInfo.processInfo.environment["MURMUR_RENDER_PREVIEW"]
    if let exportDir, !exportDir.isEmpty {
      try FileManager.default.createDirectory(
        atPath: exportDir, withIntermediateDirectories: true)
    }

    for (name, state, elapsed, hover) in states {
      let rep = try #require(
        view.renderSnapshot(state: state, time: 1.25, phaseElapsed: elapsed, hoverZone: hover),
        "Failed to render \(name)"
      )
      #expect(rep.pixelsWide > 100)
      #expect(rep.pixelsHigh > 100)
      let png = try #require(rep.representation(using: .png, properties: [:]))
      #expect(png.count > 500)

      if let exportDir, !exportDir.isEmpty {
        let path = (exportDir as NSString).appendingPathComponent("\(name).png")
        try png.write(to: URL(fileURLWithPath: path))
      }
    }
  }
}
