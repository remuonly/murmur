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

private final class WeakMonitorBox: @unchecked Sendable {
  weak var monitor: HotkeyMonitor?

  init(monitor: HotkeyMonitor) {
    self.monitor = monitor
  }
}

private final class TapResource: @unchecked Sendable {
  let tap: CFMachPort
  let source: CFRunLoopSource
  let box: WeakMonitorBox
  private var released = false
  private var releaseUserInfo: (() -> Void)?

  init(
    tap: CFMachPort,
    source: CFRunLoopSource,
    box: WeakMonitorBox,
    releaseUserInfo: @escaping () -> Void
  ) {
    self.tap = tap
    self.source = source
    self.box = box
    self.releaseUserInfo = releaseUserInfo
  }

  func invalidate() {
    guard !released else { return }
    released = true
    box.monitor = nil
    CGEvent.tapEnable(tap: tap, enable: false)
    CFRunLoopRemoveSource(CFRunLoopGetMain(), source, .commonModes)
    CFMachPortInvalidate(tap)
    if let release = releaseUserInfo {
      releaseUserInfo = nil
      DispatchQueue.main.async { release() }
    }
  }

  deinit {
    invalidate()
  }
}

@MainActor
final class HotkeyMonitor {
  static let fnKeyCode: UInt16 = 63
  static let escKeyCode: UInt16 = 53

  private var resource: TapResource?
  var onEvent: ((NSEvent) -> Bool)?
  var onInterruption: (() -> Void)?

  var isInstalled: Bool { resource != nil }

  func installIfTrusted() {
    guard resource == nil, AXIsProcessTrusted() else { return }
    let eventTypes: [UInt32] = [
      CGEventType.flagsChanged.rawValue,
      CGEventType.keyDown.rawValue,
      UInt32(NSEvent.EventType.systemDefined.rawValue),
    ]
    let mask = eventTypes.reduce(CGEventMask(0)) { $0 | (1 << $1) }
    let weakBox = WeakMonitorBox(monitor: self)
    let userInfo = Unmanaged.passRetained(weakBox).toOpaque()

    guard
      let tap = CGEvent.tapCreate(
        tap: .cgSessionEventTap,
        place: .headInsertEventTap,
        options: .defaultTap,
        eventsOfInterest: mask,
        callback: { _, type, event, pointer in
          guard let pointer else { return Unmanaged.passUnretained(event) }
          let box = Unmanaged<WeakMonitorBox>.fromOpaque(pointer).takeUnretainedValue()
          let shouldConsume = MainActor.assumeIsolated { () -> Bool in
            guard let monitor = box.monitor else { return false }
            if type == .tapDisabledByTimeout || type == .tapDisabledByUserInput {
              if let tap = monitor.resource?.tap { CGEvent.tapEnable(tap: tap, enable: true) }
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
        userInfo: userInfo
      )
    else {
      Unmanaged<WeakMonitorBox>.fromOpaque(userInfo).release()
      return
    }

    guard let source = CFMachPortCreateRunLoopSource(nil, tap, 0) else {
      CFMachPortInvalidate(tap)
      Unmanaged<WeakMonitorBox>.fromOpaque(userInfo).release()
      return
    }

    let handle = TapResource(tap: tap, source: source, box: weakBox) {
      Unmanaged<WeakMonitorBox>.fromOpaque(userInfo).release()
    }
    resource = handle
    CFRunLoopAddSource(CFRunLoopGetMain(), source, .commonModes)
    CGEvent.tapEnable(tap: tap, enable: true)
  }

  func invalidate() {
    resource?.invalidate()
    resource = nil
  }
}
