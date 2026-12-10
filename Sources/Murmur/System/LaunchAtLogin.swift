import Foundation
import ServiceManagement

enum LaunchAtLogin {
  static var isEnabled: Bool {
    SMAppService.mainApp.status == .enabled
  }

  static func setEnabled(_ enabled: Bool) {
    let service = SMAppService.mainApp
    do {
      if enabled {
        if service.status != .enabled && service.status != .requiresApproval {
          try service.register()
        }
      } else {
        if service.status == .enabled || service.status == .requiresApproval {
          try service.unregister()
        }
      }
    } catch {
      // Ignore registration failure when running ad-hoc outside /Applications.
    }
    if enabled && service.status == .requiresApproval {
      SMAppService.openSystemSettingsLoginItems()
    }
  }
}
