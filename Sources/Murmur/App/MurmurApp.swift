import AVFoundation
import AppKit

@main
enum MurmurMain {
  @MainActor
  static func main() {
    let app = NSApplication.shared
    let delegate = MurmurAppDelegate()
    app.delegate = delegate
    app.setActivationPolicy(.accessory)
    app.run()
  }
}

@MainActor
final class MurmurAppDelegate: NSObject, NSApplicationDelegate, NSMenuDelegate {
  let engine = DictationEngine()
  let updater = AppUpdater()
  private var statusItem: NSStatusItem?
  private let statusMenu = NSMenu()
  private var symbolImageCache: [String: NSImage] = [:]
  private var lastAppliedSymbol: String?
  private var lastAppliedToolTip: String?

  func applicationDidFinishLaunching(_ notification: Notification) {
    setupStatusItem()

    engine.onStateChange = { [weak self] in
      self?.updateStatusIcon()
    }
    engine.onNoticeAction = { [weak self] signal in
      self?.handleNoticeAction(signal)
    }
    updater.onStateChange = { [weak self] in
      self?.updateStatusIcon()
    }
    engine.install()
    updater.startBackgroundChecks { [weak self] in
      self?.engine.configStore.checkUpdatesEnabled ?? true
    }
    updateStatusIcon()
  }

  func applicationWillTerminate(_ notification: Notification) {
    updater.stopBackgroundChecks()
    engine.shutdown()
    MurmurLog.flush()
  }

  private func setupStatusItem() {
    let item = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
    statusMenu.delegate = self
    statusMenu.autoenablesItems = false
    item.menu = statusMenu
    statusItem = item
    updateStatusIcon()
  }

  private func updateStatusIcon() {
    guard let button = statusItem?.button else { return }
    let symbol = engine.menuBarSymbol
    if symbol != lastAppliedSymbol {
      lastAppliedSymbol = symbol
      if let cached = symbolImageCache[symbol] {
        button.image = cached
      } else if let image = NSImage(systemSymbolName: symbol, accessibilityDescription: "Murmur") {
        image.isTemplate = true
        symbolImageCache[symbol] = image
        button.image = image
      }
    }
    let nextToolTip: String
    if let release = updater.availableRelease {
      nextToolTip = "Murmur — \(engine.statusSummary)（发现新版本 v\(release.version)）"
    } else {
      nextToolTip = "Murmur — \(engine.statusSummary)"
    }
    if nextToolTip != lastAppliedToolTip {
      lastAppliedToolTip = nextToolTip
      button.toolTip = nextToolTip
    }
  }

  // MARK: - Read-Only Native NSMenu (Zero In-App Config Editing UI)
  func menuNeedsUpdate(_ menu: NSMenu) {
    engine.configStore.reloadIfChanged(notify: true)
    engine.refreshSystemState()
    menu.removeAllItems()

    let statusItem = NSMenuItem(title: engine.statusSummary, action: nil, keyEquivalent: "")
    statusItem.isEnabled = false
    menu.addItem(statusItem)

    // System permission shortcuts — only surfaced when action is genuinely required
    if !engine.accessibilityTrusted {
      let item = NSMenuItem(
        title: "授予辅助功能权限…", action: #selector(openAccessibilitySettings), keyEquivalent: "")
      item.target = self
      menu.addItem(item)
    }
    if !engine.micAuthorized {
      let item = NSMenuItem(
        title: "授予麦克风权限…", action: #selector(requestOrOpenMicrophone), keyEquivalent: "")
      item.target = self
      menu.addItem(item)
    }
    if !engine.globeSetting.isClean {
      let item = NSMenuItem(
        title: "建议将「地球键」设为不执行操作…",
        action: #selector(openKeyboardSettings),
        keyEquivalent: ""
      )
      item.target = self
      menu.addItem(item)
    }

    menu.addItem(.separator())

    // External config.json & log shortcuts (changes hot-reload automatically; no manual reload button)
    let openConfig = NSMenuItem(
      title: "打开配置",
      action: #selector(openConfigFile),
      keyEquivalent: ""
    )
    openConfig.target = self
    menu.addItem(openConfig)

    let openLog = NSMenuItem(
      title: "运行日志",
      action: #selector(openLogFile),
      keyEquivalent: ""
    )
    openLog.target = self
    openLog.isEnabled = FileManager.default.fileExists(atPath: MurmurLog.logFileURL.path)
    menu.addItem(openLog)

    if engine.hasCustomHUDPosition {
      let resetPos = NSMenuItem(
        title: "重置悬浮窗位置",
        action: #selector(resetHUDPosition),
        keyEquivalent: ""
      )
      resetPos.target = self
      menu.addItem(resetPos)
    }

    let updateItem = NSMenuItem(
      title: updater.menuTitle,
      action: #selector(handleUpdateMenuAction),
      keyEquivalent: ""
    )
    updateItem.target = self
    updateItem.isEnabled = !updater.isBusy
    menu.addItem(updateItem)

    menu.addItem(.separator())

    let quit = NSMenuItem(
      title: "退出 Murmur", action: #selector(NSApplication.terminate(_:)), keyEquivalent: "q")
    menu.addItem(quit)
  }

  private func handleNoticeAction(_ signal: NoticeSignal) {
    switch signal {
    case .missingKey, .configError:
      openConfigFile()
    case .missingMic:
      requestOrOpenMicrophone()
    case .error:
      if FileManager.default.fileExists(atPath: MurmurLog.logFileURL.path) {
        openLogFile()
      }
    }
  }

  @objc private func openConfigFile() {
    engine.configStore.ensureTemplateExists()
    NSWorkspace.shared.open(engine.configStore.fileURL)
  }

  @objc private func handleUpdateMenuAction() {
    if let release = updater.availableRelease {
      updater.promptInstall(release)
    } else {
      updater.checkForUpdates(userInitiated: true)
    }
  }

  @objc private func openLogFile() {
    NSWorkspace.shared.open(MurmurLog.logFileURL)
  }

  @objc private func resetHUDPosition() {
    engine.resetCapsulePosition()
  }

  @objc private func openAccessibilitySettings() {
    let options = ["AXTrustedCheckOptionPrompt": true] as CFDictionary
    _ = AXIsProcessTrustedWithOptions(options)
    if let url = URL(
      string: "x-apple.systempreferences:com.apple.preference.security?Privacy_Accessibility")
    {
      NSWorkspace.shared.open(url)
    }
  }

  @objc private func requestOrOpenMicrophone() {
    switch AVCaptureDevice.authorizationStatus(for: .audio) {
    case .notDetermined:
      Task {
        _ = await AVCaptureDevice.requestAccess(for: .audio)
        await MainActor.run {
          self.engine.refreshSystemState()
          self.updateStatusIcon()
        }
      }
    default:
      if let url = URL(
        string: "x-apple.systempreferences:com.apple.preference.security?Privacy_Microphone")
      {
        NSWorkspace.shared.open(url)
      }
    }
  }

  @objc private func openKeyboardSettings() {
    if let url = URL(string: "x-apple.systempreferences:com.apple.Keyboard-Settings.extension") {
      NSWorkspace.shared.open(url)
    }
  }
}
