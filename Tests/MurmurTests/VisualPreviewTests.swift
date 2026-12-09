import AppKit
import SwiftUI
import XCTest

@testable import Murmur

private enum PreviewBackdropKind {
  case wallpaper
  case darkCode
  case lightDoc
}

private struct PreviewBackdropView: View {
  let kind: PreviewBackdropKind

  var body: some View {
    switch kind {
    case .wallpaper:
      ZStack {
        LinearGradient(
          colors: [
            Color(red: 0.14, green: 0.34, blue: 0.68),
            Color(red: 0.36, green: 0.56, blue: 0.86),
            Color(red: 0.96, green: 0.68, blue: 0.50),
            Color(red: 0.90, green: 0.42, blue: 0.46),
          ],
          startPoint: .topLeading,
          endPoint: .bottomTrailing
        )
        // High-contrast crisp optical bands so genuine Liquid Glass lensing bends visibly at edges.
        VStack(spacing: 28) {
          ForEach(0..<10, id: \.self) { row in
            HStack(spacing: 40) {
              Capsule()
                .fill(Color.white.opacity(row.isMultiple(of: 2) ? 0.34 : 0.16))
                .frame(width: 240, height: 18)
              Circle()
                .fill(
                  row.isMultiple(of: 2)
                    ? Color(red: 0.18, green: 0.86, blue: 0.78).opacity(0.55)
                    : Color(red: 1.0, green: 0.84, blue: 0.28).opacity(0.60)
                )
                .frame(width: 54, height: 54)
              RoundedRectangle(cornerRadius: 12, style: .continuous)
                .fill(Color(red: 0.12, green: 0.18, blue: 0.42).opacity(0.45))
                .frame(width: 280, height: 26)
            }
          }
        }
      }

    case .darkCode:
      ZStack {
        Color(red: 0.095, green: 0.105, blue: 0.13)
        VStack(alignment: .leading, spacing: 11) {
          let lines: [(String, Color)] = [
            ("import SwiftUI", Color(red: 0.86, green: 0.52, blue: 0.98)),
            ("struct OpticalCapsule: View {", Color(red: 0.42, green: 0.82, blue: 1.0)),
            ("  @Namespace private var glassNS", Color(red: 0.68, green: 0.74, blue: 0.84)),
            ("  var body: some View {", Color(red: 0.86, green: 0.52, blue: 0.98)),
            ("    GlassEffectContainer(spacing: 16) {", Color(red: 0.48, green: 0.90, blue: 0.68)),
            ("      CapsuleContent().glassEffect(.regular, in: Capsule())", Color(red: 0.98, green: 0.76, blue: 0.42)),
            ("        .glassEffectID(\"capsule\", in: glassNS)", Color(red: 0.98, green: 0.62, blue: 0.56)),
            ("    }", Color(red: 0.68, green: 0.74, blue: 0.84)),
            ("  }", Color(red: 0.68, green: 0.74, blue: 0.84)),
            ("}", Color(red: 0.68, green: 0.74, blue: 0.84)),
          ]
          ForEach(0..<22, id: \.self) { idx in
            let item = lines[idx % lines.count]
            HStack(spacing: 16) {
              Text(String(format: "%2d", idx + 1))
                .font(.system(size: 13, design: .monospaced))
                .foregroundStyle(Color.white.opacity(0.25))
              Text(item.0)
                .font(.system(size: 14, design: .monospaced))
                .foregroundStyle(item.1)
            }
          }
        }
        .padding(44)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
      }

    case .lightDoc:
      ZStack {
        Color.white
        VStack(alignment: .leading, spacing: 14) {
          Text("产品架构评审纪要")
            .font(.system(size: 24, weight: .bold))
            .foregroundStyle(Color(white: 0.12))
          ForEach(0..<14, id: \.self) { idx in
            Text(
              "第 \(idx + 1) 条：在灰度阶段优先确认核心链路稳定性，所有客户端升级需在测试环境验证零退化后再逐步放量，保持极简体验与低延迟响应。"
            )
            .font(.system(size: 14))
            .foregroundStyle(Color(white: 0.24))
          }
        }
        .padding(48)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
      }
    }
  }
}

final class VisualPreviewTests: XCTestCase {
  @MainActor
  func testCaptureLiquidGlassPreviews() async throws {
    guard ProcessInfo.processInfo.environment["MURMUR_RENDER_PREVIEW"] == "1" else {
      throw XCTSkip("设置 MURMUR_RENDER_PREVIEW=1 渲染原生 Liquid Glass 预览图")
    }

    let app = NSApplication.shared
    app.setActivationPolicy(.accessory)
    app.finishLaunching()

    let outDir = URL(
      fileURLWithPath: ProcessInfo.processInfo.environment["MURMUR_PREVIEW_DIR"]
        ?? FileManager.default.currentDirectoryPath + "/dist/预览")
    try FileManager.default.createDirectory(at: outDir, withIntermediateDirectories: true)

    guard let screen = NSScreen.main else {
      XCTFail("缺少主显示器")
      return
    }

    func pump(_ seconds: TimeInterval = 0.35) async {
      let until = Date().addingTimeInterval(seconds)
      while Date() < until {
        while let e = app.nextEvent(
          matching: .any, until: .distantPast, inMode: .default, dequeue: true)
        {
          app.sendEvent(e)
        }
        try? await Task.sleep(for: .milliseconds(16))
      }
    }

    /// Captures a real composite screen region (including live backdrop behind Liquid Glass).
    func captureComposite(around frame: NSRect, padding: CGFloat, name: String) throws {
      let screenH = screen.frame.height
      let rect = frame.insetBy(dx: -padding, dy: -padding).intersection(screen.frame)
      let cgY = screenH - rect.maxY
      let region = "\(Int(rect.minX)),\(Int(cgY)),\(Int(rect.width)),\(Int(rect.height))"
      let path = outDir.appendingPathComponent(name).path
      let proc = Process()
      proc.executableURL = URL(fileURLWithPath: "/usr/sbin/screencapture")
      proc.arguments = ["-R", region, "-x", path]
      try proc.run()
      proc.waitUntilExit()
      XCTAssertEqual(proc.terminationStatus, 0, "screencapture failed for \(name)")
    }

    func makeBackdropWindow(_ kind: PreviewBackdropKind) -> NSWindow {
      let size = NSSize(width: 960, height: 680)
      let origin = NSPoint(
        x: screen.frame.midX - size.width / 2,
        y: screen.frame.midY - size.height / 2
      )
      let win = NSWindow(
        contentRect: NSRect(origin: origin, size: size),
        styleMask: [.borderless],
        backing: .buffered,
        defer: false
      )
      win.level = .floating
      win.isOpaque = true
      win.hasShadow = false
      win.contentViewController = NSHostingController(rootView: PreviewBackdropView(kind: kind))
      win.orderFrontRegardless()
      return win
    }

    func centerWindow(_ window: NSWindow, over backdrop: NSWindow) {
      let origin = NSPoint(
        x: backdrop.frame.midX - window.frame.width / 2,
        y: backdrop.frame.midY - window.frame.height / 2
      )
      window.setFrameOrigin(origin)
      window.order(.above, relativeTo: backdrop.windowNumber)
    }

    let defaults = UserDefaults(suiteName: UUID().uuidString)!
    let board = NSPasteboard.withUniqueName()
    let state = Coordinator(defaults: defaults, clipboard: ClipboardVault(board: board))
    state.soundEnabled = false
    state.hasAPIKey = true
    state.micAuthorized = true
    state.accessibilityTrusted = true
    state.globeSetting = .doNothing
    state.level = 0.62
    state.bands = [0.24, 0.55, 0.82, 0.94, 0.78, 0.48, 0.22]
    state.monitorBands = [0.20, 0.48, 0.78, 0.92, 0.74, 0.44, 0.22]

    defer {
      state.cancel()
      board.releaseGlobally()
    }

    // 1. Capsule HUD Previews over REAL Backdrops (Colorful Wallpaper, Light Doc, Dark Code)
    let panel = CapsulePanel(state)
    panel.level = .statusBar
    state.panel = panel

    let wallpaperBg = makeBackdropWindow(.wallpaper)
    panel.appearance = NSAppearance(named: .aqua)
    state.phase = .listening
    state.handsFree = true
    state.mode = .verbatim
    state.final = ""
    state.interim = ""
    panel.present()
    await pump(0.45)
    centerWindow(panel, over: wallpaperBg)
    await pump(0.25)
    try captureComposite(around: panel.frame, padding: 18, name: "胶囊-起手水滴.png")

    state.final = "先别上线，"
    state.interim = "等我确认一下测试数据。"
    await pump(0.4)
    centerWindow(panel, over: wallpaperBg)
    await pump(0.2)
    try captureComposite(around: panel.frame, padding: 18, name: "短句胶囊.png")

    state.mode = .smart
    state.clipboardRoute = true
    state.final = "明天上午十点同步评审结果，"
    state.interim = "先把草稿发群里。"
    await pump(0.4)
    centerWindow(panel, over: wallpaperBg)
    await pump(0.2)
    try captureComposite(around: panel.frame, padding: 18, name: "胶囊-SMART剪贴板.png")

    state.mode = .verbatim
    state.clipboardRoute = false
    state.final = (1...12).map { "第\($0)段，先按百分之十五，呃，我改一下，百分之五十。" }.joined(
      separator: " ")
    state.interim = "哦对，先别上线。"
    await pump(0.45)
    centerWindow(panel, over: wallpaperBg)
    await pump(0.2)
    try captureComposite(around: panel.frame, padding: 18, name: "长稿胶囊.png")

    state.final = "先别动生产环境，只看测试环境的灰度结果"
    state.interim = ""
    state.message = "尾句尚未确认"
    state.phase = .review
    state.reviewID = UUID()
    await pump(0.45)
    centerWindow(panel, over: wallpaperBg)
    await pump(0.2)
    try captureComposite(around: panel.frame, padding: 18, name: "胶囊-待核对.png")

    state.final = ""
    state.interim = ""
    state.message = "连接超时，请检查网络或密钥"
    state.phase = .review
    state.reviewID = nil
    await pump(0.4)
    centerWindow(panel, over: wallpaperBg)
    await pump(0.2)
    try captureComposite(around: panel.frame, padding: 18, name: "胶囊-异常空稿.png")

    state.phase = .notice(.missingKey)
    await pump(0.35)
    centerWindow(panel, over: wallpaperBg)
    await pump(0.2)
    try captureComposite(around: panel.frame, padding: 18, name: "胶囊-缺密钥提示.png")

    // Light Document Backdrop check
    let lightDocBg = makeBackdropWindow(.lightDoc)
    wallpaperBg.orderOut(nil)
    state.phase = .listening
    state.handsFree = false
    state.mode = .verbatim
    state.final = "先别上线，"
    state.interim = "等我确认一下测试数据。"
    await pump(0.4)
    centerWindow(panel, over: lightDocBg)
    await pump(0.2)
    try captureComposite(around: panel.frame, padding: 18, name: "浅色文档-短句胶囊.png")
    lightDocBg.orderOut(nil)

    // Dark Code Editor Backdrop check
    let darkCodeBg = makeBackdropWindow(.darkCode)
    panel.appearance = NSAppearance(named: .darkAqua)
    state.phase = .listening
    state.handsFree = true
    state.mode = .verbatim
    state.clipboardRoute = false
    state.final = ""
    state.interim = ""
    await pump(0.4)
    centerWindow(panel, over: darkCodeBg)
    await pump(0.2)
    try captureComposite(around: panel.frame, padding: 18, name: "深色-胶囊-起手水滴.png")

    state.final = "先别上线，"
    state.interim = "等我确认一下测试数据。"
    await pump(0.4)
    centerWindow(panel, over: darkCodeBg)
    await pump(0.2)
    try captureComposite(around: panel.frame, padding: 18, name: "深色-短句胶囊.png")

    state.mode = .smart
    state.clipboardRoute = true
    state.final = "明天上午十点同步评审结果，"
    state.interim = "先把草稿发群里。"
    await pump(0.4)
    centerWindow(panel, over: darkCodeBg)
    await pump(0.2)
    try captureComposite(around: panel.frame, padding: 18, name: "深色-胶囊-SMART剪贴板.png")

    state.mode = .verbatim
    state.clipboardRoute = false
    state.final = "先别动生产环境，只看测试环境的灰度结果"
    state.interim = ""
    state.message = "尾句尚未确认"
    state.phase = .review
    state.reviewID = UUID()
    await pump(0.4)
    centerWindow(panel, over: darkCodeBg)
    await pump(0.2)
    try captureComposite(around: panel.frame, padding: 18, name: "深色-胶囊-待核对.png")
    panel.orderOut(nil)

    // 2. Menu Bar Popover Previews (True Native NSGlassEffectView container over Real Backdrops)
    state.phase = .idle
    state.handsFree = false
    state.mode = .verbatim
    state.drafts = [
      Draft(
        text: "先别动生产环境，只看测试环境，等确认权限开了再灰度发布。",
        destination: .cursor,
        mode: .verbatim
      ),
      Draft(text: "明早十点我先把接口文档发你。", destination: .clipboard, mode: .smart),
    ]

    func makePopoverWindow(appearance: NSAppearance.Name, over backdrop: NSWindow) -> NSWindow {
      let host = NSHostingController(
        rootView: MenuBarPopover(state: state, openSettings: { _ in })
          .glassEffect(.regular, in: RoundedRectangle(cornerRadius: 26, style: .continuous))
          .padding(18)
      )
      let win = NSWindow(contentViewController: host)
      win.appearance = NSAppearance(named: appearance)
      win.level = .statusBar
      win.styleMask = [.borderless]
      win.isOpaque = false
      win.backgroundColor = .clear
      win.hasShadow = false
      win.orderFrontRegardless()
      centerWindow(win, over: backdrop)
      return win
    }

    wallpaperBg.orderFrontRegardless()
    darkCodeBg.orderOut(nil)

    let popWin = makePopoverWindow(appearance: .aqua, over: wallpaperBg)
    await pump(0.45)
    centerWindow(popWin, over: wallpaperBg)
    await pump(0.15)
    try captureComposite(around: popWin.frame, padding: 10, name: "菜单栏.png")

    state.drafts = []
    await pump(0.4)
    centerWindow(popWin, over: wallpaperBg)
    await pump(0.15)
    try captureComposite(around: popWin.frame, padding: 10, name: "菜单栏-空态.png")

    state.phase = .listening
    state.handsFree = true
    await pump(0.4)
    centerWindow(popWin, over: wallpaperBg)
    await pump(0.15)
    try captureComposite(around: popWin.frame, padding: 10, name: "菜单栏-听写中.png")
    state.phase = .idle
    state.handsFree = false

    state.hasAPIKey = false
    state.micAuthorized = false
    state.drafts = [
      Draft(text: "第一条待核对草稿，保留以防丢稿。", destination: .review, mode: .verbatim),
      Draft(text: "第二条待核对草稿，待用户确认。", destination: .review, mode: .smart),
    ]
    state.holdingOverflow = Draft(text: "第三条新草稿", destination: .review, mode: .verbatim)
    await pump(0.4)
    centerWindow(popWin, over: wallpaperBg)
    await pump(0.15)
    try captureComposite(around: popWin.frame, padding: 10, name: "菜单栏-满槽与缺项.png")
    popWin.orderOut(nil)

    state.hasAPIKey = true
    state.micAuthorized = true
    state.holdingOverflow = nil
    state.drafts = [
      Draft(
        text: "先别动生产环境，只看测试环境，等确认权限开了再灰度发布。",
        destination: .cursor,
        mode: .verbatim
      ),
      Draft(text: "明早十点我先把接口文档发你。", destination: .clipboard, mode: .smart),
    ]

    darkCodeBg.orderFrontRegardless()
    wallpaperBg.orderOut(nil)
    let darkPopWin = makePopoverWindow(appearance: .darkAqua, over: darkCodeBg)
    await pump(0.45)
    centerWindow(darkPopWin, over: darkCodeBg)
    await pump(0.15)
    try captureComposite(around: darkPopWin.frame, padding: 10, name: "深色-菜单栏.png")
    darkPopWin.orderOut(nil)

    // 3. Settings Window Previews (Native 720×500 NavigationSplitView + Form over Real Backdrops)
    func captureSettings(
      tab: SettingsTab,
      appearance: NSAppearance.Name,
      over backdrop: NSWindow,
      filename: String,
      micAuthorized: Bool = true
    ) async throws {
      let settingsWin = NSWindow(
        contentViewController: NSHostingController(
          rootView: SettingsView(state: state, selectedTab: .constant(tab))
        )
      )
      settingsWin.appearance = NSAppearance(named: appearance)
      settingsWin.level = .statusBar
      settingsWin.styleMask = [.titled, .closable, .fullSizeContentView]
      settingsWin.titlebarAppearsTransparent = true
      settingsWin.titleVisibility = .hidden
      settingsWin.setContentSize(NSSize(width: 720, height: 544))
      settingsWin.orderFrontRegardless()
      await pump(0.20)
      state.micAuthorized = micAuthorized
      state.accessibilityTrusted = true
      state.globeSetting = .doNothing
      centerWindow(settingsWin, over: backdrop)
      await pump(0.35)
      try captureComposite(around: settingsWin.frame, padding: 20, name: filename)
      settingsWin.orderOut(nil)
    }

    wallpaperBg.orderFrontRegardless()
    darkCodeBg.orderOut(nil)

    for (tab, filename) in [
      (SettingsTab.trigger, "设置-触发.png"),
      (SettingsTab.audio, "设置-声音.png"),
      (SettingsTab.engine, "设置-引擎.png"),
    ] {
      try await captureSettings(
        tab: tab, appearance: .aqua, over: wallpaperBg, filename: filename, micAuthorized: true)
    }

    try await captureSettings(
      tab: .audio, appearance: .aqua, over: wallpaperBg, filename: "设置-声音-未授权.png",
      micAuthorized: false)

    state.hasAPIKey = false
    try await captureSettings(
      tab: .engine, appearance: .aqua, over: wallpaperBg, filename: "设置-引擎-未配密钥.png",
      micAuthorized: true)
    state.hasAPIKey = true

    darkCodeBg.orderFrontRegardless()
    wallpaperBg.orderOut(nil)

    for (tab, filename) in [
      (SettingsTab.trigger, "深色-设置-触发.png"),
      (SettingsTab.audio, "深色-设置-声音.png"),
      (SettingsTab.engine, "深色-设置-引擎.png"),
    ] {
      try await captureSettings(
        tab: tab, appearance: .darkAqua, over: darkCodeBg, filename: filename, micAuthorized: true)
    }

    darkCodeBg.orderOut(nil)
    wallpaperBg.orderOut(nil)
  }
}
