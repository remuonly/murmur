import AppKit

enum GlobeKeySetting: Equatable, Sendable {
  case doNothing
  case systemAssigned(Int)

  var isClean: Bool {
    if case .doNothing = self { return true }
    return false
  }

  static func current() -> GlobeKeySetting {
    let raw = UserDefaults(suiteName: "com.apple.HIToolbox")?.object(forKey: "AppleFnUsageType")
    let value = (raw as? Int) ?? 0
    return value == 0 ? .doNothing : .systemAssigned(value)
  }
}

@MainActor
final class HotkeyMonitor {
  static let fnKeyCode: UInt16 = 63
  static let escKeyCode: UInt16 = 53

  private var tap: CFMachPort?
  var onEvent: ((NSEvent) -> Bool)?
  var onInterruption: (() -> Void)?

  var isInstalled: Bool { tap != nil }

  func installIfTrusted() {
    guard tap == nil, AXIsProcessTrusted() else { return }
    let eventTypes: [UInt32] = [
      CGEventType.flagsChanged.rawValue,
      CGEventType.keyDown.rawValue,
      UInt32(NSEvent.EventType.systemDefined.rawValue),
    ]
    let mask = eventTypes.reduce(CGEventMask(0)) { $0 | (1 << $1) }
    tap = CGEvent.tapCreate(
      tap: .cgSessionEventTap,
      place: .headInsertEventTap,
      options: .defaultTap,
      eventsOfInterest: mask,
      callback: { _, type, event, pointer in
        guard let pointer else { return Unmanaged.passUnretained(event) }
        let shouldConsume = MainActor.assumeIsolated { () -> Bool in
          let monitor = Unmanaged<HotkeyMonitor>.fromOpaque(pointer).takeUnretainedValue()
          if type == .tapDisabledByTimeout || type == .tapDisabledByUserInput {
            if let tap = monitor.tap { CGEvent.tapEnable(tap: tap, enable: true) }
            monitor.onInterruption?()
            return false
          }
          if let nsEvent = NSEvent(cgEvent: event), monitor.onEvent?(nsEvent) == true {
            return true
          }
          return false
        }
        return shouldConsume ? nil : Unmanaged.passUnretained(event)
      },
      userInfo: Unmanaged.passUnretained(self).toOpaque()
    )

    if let tap {
      CFRunLoopAddSource(
        CFRunLoopGetMain(),
        CFMachPortCreateRunLoopSource(nil, tap, 0),
        .commonModes
      )
      CGEvent.tapEnable(tap: tap, enable: true)
    }
  }

  func invalidate() {
    if let tap {
      CGEvent.tapEnable(tap: tap, enable: false)
      CFMachPortInvalidate(tap)
      self.tap = nil
    }
  }
}
