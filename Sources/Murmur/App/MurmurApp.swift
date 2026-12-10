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
    let image = NSImage(systemSymbolName: engine.menuBarSymbol, accessibilityDescription: "Murmur")
    image?.isTemplate = true
    button.image = image
    if let release = updater.availableRelease {
      button.toolTip = "Murmur — \(engine.statusSummary)（发现新版本 v\(release.version)）"
    } else {
      button.toolTip = "Murmur — \(engine.statusSummary)"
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
    var hasAttention = false
    if !engine.accessibilityTrusted {
      hasAttention = true
      let item = NSMenuItem(
        title: "授予辅助功能权限…", action: #selector(openAccessibilitySettings), keyEquivalent: "")
      item.target = self
      menu.addItem(item)
    }
    if !engine.micAuthorized {
      hasAttention = true
      let item = NSMenuItem(
        title: "授予麦克风权限…", action: #selector(requestOrOpenMicrophone), keyEquivalent: "")
      item.target = self
      menu.addItem(item)
    }
    if !engine.globeSetting.isClean {
      hasAttention = true
      let item = NSMenuItem(
        title: "建议将「地球键」设为不执行操作…",
        action: #selector(openKeyboardSettings),
        keyEquivalent: ""
      )
      item.target = self
      menu.addItem(item)
    }

    if hasAttention {
      menu.addItem(.separator())
    } else {
      menu.addItem(.separator())
    }

    // Last transcript fallback safety net
    if let last = engine.lastTranscript {
      let preview = Self.truncatedPreview(last.text, maxLength: 26)
      let copyItem = NSMenuItem(
        title: "拷贝上次听写：「\(preview)」",
        action: #selector(copyLastTranscript),
        keyEquivalent: ""
      )
      copyItem.target = self
      menu.addItem(copyItem)

      if engine.clipboard.restorable {
        let restoreItem = NSMenuItem(
          title: "恢复粘贴前剪贴板",
          action: #selector(restorePreviousClipboard),
          keyEquivalent: ""
        )
        restoreItem.target = self
        menu.addItem(restoreItem)
      }
      menu.addItem(.separator())
    }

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

  @objc private func copyLastTranscript() {
    guard let text = engine.lastTranscript?.text else { return }
    _ = engine.clipboard.write(text)
  }

  @objc private func restorePreviousClipboard() {
    engine.clipboard.restore()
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

  private static func truncatedPreview(_ text: String, maxLength: Int) -> String {
    let singleLine = text.replacingOccurrences(of: "\n", with: " ")
    guard singleLine.count > maxLength else { return singleLine }
    return String(singleLine.prefix(maxLength)) + "…"
  }
}
