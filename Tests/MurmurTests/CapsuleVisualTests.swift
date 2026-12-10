import AppKit
import Testing

@testable import Murmur

@Suite("Stage Monitor HUD (Plan 4: 108×36pt Dual-Layer Smoked Glass)")
@MainActor
struct CapsuleVisualTests {
  @Test("Stage monitor keeps 36pt proportion, never steals focus, and shows zero text")
  func stageMonitorGeometryAndFocusIsolation() {
    let panel = CapsulePanel()
    #expect(!panel.canBecomeKey)
    #expect(!panel.canBecomeMain)

    let ptt = CapsuleVisualState(phase: .listening, handsFree: false, clipboardRoute: false)
    let handsFree = CapsuleVisualState(phase: .listening, handsFree: true, clipboardRoute: false)
    let clipRoute = CapsuleVisualState(phase: .listening, handsFree: false, clipboardRoute: true)
    let finalizing = CapsuleVisualState(phase: .finalizing, handsFree: false, clipboardRoute: false)
    let feedback = CapsuleVisualState(phase: .feedback(.cursor), handsFree: false, clipboardRoute: false)
    let empty = CapsuleVisualState(phase: .empty)
    let setup = CapsuleVisualState(phase: .notice(.missingKey(.gemini)))
    let error = CapsuleVisualState(phase: .notice(.error("连接超时")))

    #expect(ptt.pillSize == CGSize(width: 108, height: 36))
    #expect(handsFree.pillSize == CGSize(width: 108, height: 36))
    #expect(clipRoute.pillSize == CGSize(width: 126, height: 36))
    #expect(finalizing.pillSize == CGSize(width: 92, height: 36))
    #expect(feedback.pillSize == CGSize(width: 84, height: 36))
    #expect(empty.pillSize == CGSize(width: 80, height: 36))
    #expect(setup.pillSize == CGSize(width: 88, height: 36))
    #expect(error.pillSize == CGSize(width: 88, height: 36))
  }

  @Test("Stage monitor snapshots render cleanly across all 8 states")
  func stageMonitorSnapshotsRender() throws {
    let view = OpticalCapsuleView()
    let states: [(String, CapsuleVisualState, TimeInterval)] = [
      (
        "stage-01-ptt",
        CapsuleVisualState(phase: .listening, handsFree: false, clipboardRoute: false, level: 0.78),
        0.50
      ),
      (
        "stage-02-handsfree",
        CapsuleVisualState(phase: .listening, handsFree: true, clipboardRoute: false, level: 0.68),
        0.50
      ),
      (
        "stage-03-clipboard",
        CapsuleVisualState(phase: .listening, handsFree: true, clipboardRoute: true, level: 0.58),
        0.50
      ),
      (
        "stage-04-finalizing",
        CapsuleVisualState(phase: .finalizing, handsFree: false, clipboardRoute: false),
        0.40
      ),
      (
        "stage-05-done-cursor",
        CapsuleVisualState(phase: .feedback(.cursor), handsFree: false, clipboardRoute: false),
        0.26
      ),
      (
        "stage-06-empty-settle",
        CapsuleVisualState(phase: .empty),
        0.18
      ),
      (
        "stage-07-setup-needed",
        CapsuleVisualState(phase: .notice(.missingKey(.gemini))),
        0.22
      ),
      (
        "stage-08-runtime-error",
        CapsuleVisualState(phase: .notice(.error("连接超时"))),
        0.22
      ),
    ]

    let exportDir = ProcessInfo.processInfo.environment["MURMUR_RENDER_PREVIEW"]
    if let exportDir, !exportDir.isEmpty {
      try FileManager.default.createDirectory(
        atPath: exportDir, withIntermediateDirectories: true)
    }

    for (name, state, elapsed) in states {
      let rep = try #require(
        view.renderSnapshot(state: state, time: 1.25, phaseElapsed: elapsed),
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
