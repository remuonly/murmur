import SwiftUI

@main
struct MurmurApp: App {
  @NSApplicationDelegateAdaptor(MurmurDelegate.self) var delegate

  var body: some Scene {
    MenuBarExtra {
      MenuBarPopover(state: delegate.state) { tab in
        delegate.showPreferences(tab: tab)
      }
    } label: {
      MenuBarLabel(state: delegate.state)
    }
    .menuBarExtraStyle(.window)
    .commands {
      CommandGroup(after: .appInfo) {
        Button("设置…") {
          delegate.showPreferences()
        }
        .keyboardShortcut(",", modifiers: .command)
      }
    }
  }
}

private struct MenuBarLabel: View {
  @ObservedObject var state: Coordinator

  var body: some View {
    Image(systemName: state.menuBarSymbol)
      .symbolRenderingMode(.hierarchical)
      .accessibilityLabel("Murmur")
  }
}

@MainActor
final class MurmurDelegate: NSObject, NSApplicationDelegate, NSWindowDelegate {
  let state = Coordinator()
  private var settingsWindow: NSWindow?
  private var tabBridge = SettingsTabBridge()

  func applicationDidFinishLaunching(_ notification: Notification) {
    state.install()
    let panel = CapsulePanel(state)
    panel.onOpenSettings = { [weak self] in
      self?.showPreferences(tab: self?.preferredSetupTab ?? .trigger)
    }
    state.panel = panel

    Task { @MainActor in
      let hasKey = await Task.detached(priority: .userInitiated) { KeychainStore.hasKey() }.value
      if hasKey { state.hasAPIKey = true }
      state.keyStatusLoaded = true
      state.refreshSystemState()
      if state.needsSetup {
        showPreferences(tab: preferredSetupTab)
      }
    }
  }

  private var preferredSetupTab: SettingsTab {
    if !state.hasAPIKey { return .engine }
    if !state.micAuthorized || !state.accessibilityTrusted { return .audio }
    return .trigger
  }

  func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool
  {
    showPreferences()
    return true
  }

  func showPreferences(tab: SettingsTab? = nil) {
    if let tab { tabBridge.selectedTab = tab }

    if settingsWindow == nil {
      let root = SettingsHostView(state: state, bridge: tabBridge)
      let controller = NSHostingController(rootView: root)
      let window = NSWindow(contentViewController: controller)
      window.title = "Murmur"
      window.styleMask = [.titled, .closable, .fullSizeContentView]
      window.titlebarAppearsTransparent = true
      window.titleVisibility = .hidden
      window.isMovableByWindowBackground = true
      window.setContentSize(NSSize(width: 720, height: 544))
      window.isReleasedWhenClosed = false
      window.delegate = self
      state.settingsWindowIsKey = { [weak window] in window?.isKeyWindow == true }
      window.center()
      settingsWindow = window
    }

    NSApp.activate(ignoringOtherApps: true)
    settingsWindow?.makeKeyAndOrderFront(nil)
    state.settingsFnTestActive = tabBridge.selectedTab == .trigger
    if tabBridge.selectedTab == .audio { state.startMicMonitor() }
  }

  func windowWillClose(_ notification: Notification) {
    state.settingsFnTestActive = false
    state.stopMicMonitor()
    if state.previewActive { state.cancel() }
  }

  func applicationWillTerminate(_ notification: Notification) {
    state.shutdown()
  }
}

@MainActor
private final class SettingsTabBridge: ObservableObject {
  @Published var selectedTab: SettingsTab = .trigger
}

private struct SettingsHostView: View {
  @ObservedObject var state: Coordinator
  @ObservedObject var bridge: SettingsTabBridge

  var body: some View {
    SettingsView(state: state, selectedTab: $bridge.selectedTab)
  }
}
