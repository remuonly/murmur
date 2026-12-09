import AppKit
import Carbon

func axAttribute(_ element: AXUIElement, _ name: String) -> CFTypeRef? {
  var value: CFTypeRef?
  guard AXUIElementCopyAttributeValue(element, name as CFString, &value) == .success else {
    return nil
  }
  return value
}

func axIsSettable(_ element: AXUIElement, _ name: String) -> Bool {
  var writable = DarwinBoolean(false)
  return AXUIElementIsAttributeSettable(element, name as CFString, &writable) == .success
    && writable.boolValue
}

enum FocusStrategy: Equatable {
  /// Native AppKit/standard field where AXValue + AXSelectedTextRange are readable for verification.
  case axVerified
  /// Modern Electron / Browser / Terminal / custom editor where paste succeeds via Cmd+V even without readable AXValue.
  case blindPaste
}

@MainActor
struct FocusSnapshot {
  let field: AXUIElement?
  let app: pid_t
  let bundleID: String?
  let strategy: FocusStrategy
  let initialValueLength: Int?
  var window: AXUIElement? = nil

  private static let terminalBundleIDs: Set<String> = [
    "com.apple.Terminal",
    "com.googlecode.iterm2",
    "com.mitchellh.ghostty",
    "dev.warp.Warp-Stable",
    "io.alacritty",
    "com.github.wez.wezterm",
    "net.kovidgoyal.kitty",
    "co.zeit.hyper",
  ]

  private static let modernEditorBundleIDs: Set<String> = [
    "com.todesktop.230313mzl4w4u92",  // Cursor
    "com.microsoft.VSCode",
    "com.microsoft.VSCodeInsiders",
    "dev.zed.Zed",
    "com.apple.dt.Xcode",
    "com.tinyspeck.slackmacgap",
    "notion.id",
    "com.linear",
    "com.hnc.Discord",
    "com.anthropic.claudefordesktop",
    "com.openai.chat",
    "md.obsidian",
  ]

  static func current() -> FocusSnapshot? {
    guard AXIsProcessTrusted(), !IsSecureEventInputEnabled(),
      let frontApp = NSWorkspace.shared.frontmostApplication
    else {
      return nil
    }
    let pid = frontApp.processIdentifier
    if pid == ProcessInfo.processInfo.processIdentifier { return nil }

    let bundleID = frontApp.bundleIdentifier
    let axApp = AXUIElementCreateApplication(pid)
    AXUIElementSetMessagingTimeout(axApp, 0.15)

    // Wake up Chromium / Electron accessibility trees when needed (safe no-op elsewhere).
    var field = elementAttribute(axApp, kAXFocusedUIElementAttribute)
    let initialRole = field.flatMap { axAttribute($0, kAXRoleAttribute) as? String }
    if initialRole == nil || initialRole == "AXWindow" {
      AXUIElementSetAttributeValue(axApp, "AXManualAccessibility" as CFString, kCFBooleanTrue)
      field = elementAttribute(axApp, kAXFocusedUIElementAttribute)
    }
    let window = elementAttribute(axApp, kAXFocusedWindowAttribute)

    // Never auto-inject into password fields.
    if let field {
      AXUIElementSetMessagingTimeout(field, 0.15)
      let role = axAttribute(field, kAXRoleAttribute) as? String ?? ""
      guard !role.isEmpty, isSafeInput(field, role: role),
        axAttribute(field, kAXEnabledAttribute) as? Bool != false
      else { return nil }

      let isStandardTextRole =
        [
          "AXTextArea", "AXTextField", "AXComboBox", "AXSearchField",
        ].contains(role)

      let writableSelection = axIsSettable(field, kAXSelectedTextAttribute)
      let writableValue = axIsSettable(field, kAXValueAttribute)
      let editableFlag = (axAttribute(field, "AXEditable") as? Bool) == true
      let hasSelectionRange = axAttribute(field, kAXSelectedTextRangeAttribute) != nil
      let webContainer = role == "AXWebArea" || role == "AXGroup"
      if writableSelection || editableFlag
        || (writableValue && (isStandardTextRole || (webContainer && hasSelectionRange)))
      {
        let readableValue = axAttribute(field, kAXValueAttribute) as? String
        let canVerify = readableValue != nil && hasSelectionRange
        return FocusSnapshot(
          field: field,
          app: pid,
          bundleID: bundleID,
          strategy: canVerify ? .axVerified : .blindPaste,
          initialValueLength: readableValue?.count, window: window
        )
      }

      // Some terminals and modern editors focus a container around their input surface.
      if let bundleID,
        terminalBundleIDs.contains(bundleID) || modernEditorBundleIDs.contains(bundleID)
          || bundleID.hasPrefix("com.jetbrains.")
      {
        let terminalArea = terminalBundleIDs.contains(bundleID) && role == "AXTextArea"
        if terminalArea || ["AXGroup", "AXScrollArea", "AXLayoutArea"].contains(role),
          window != nil
        {
          return FocusSnapshot(
            field: field,
            app: pid,
            bundleID: bundleID,
            strategy: .blindPaste,
            initialValueLength: nil, window: window
          )
        }
      }
      return nil
    }

    return nil
  }

  static func isProtected(role: String, subrole: String, protectedContent: Bool) -> Bool {
    protectedContent || role == "AXSecureTextField" || subrole == "AXSecureTextField"
  }

  private static func isSafeInput(_ field: AXUIElement, role: String) -> Bool {
    var subrole: CFTypeRef?
    var protectedContent: CFTypeRef?
    let subroleStatus = AXUIElementCopyAttributeValue(
      field, kAXSubroleAttribute as CFString, &subrole)
    let protectionStatus = AXUIElementCopyAttributeValue(
      field, "AXProtectedContent" as CFString, &protectedContent)
    let readable: [AXError] = [.success, .noValue, .attributeUnsupported]
    return readable.contains(subroleStatus) && readable.contains(protectionStatus)
      && !isProtected(
        role: role, subrole: subrole as? String ?? "",
        protectedContent: protectedContent as? Bool == true)
  }

  private static func elementAttribute(_ source: AXUIElement, _ attribute: String) -> AXUIElement? {
    guard let obj = axAttribute(source, attribute), CFGetTypeID(obj) == AXUIElementGetTypeID()
    else { return nil }
    return (obj as! AXUIElement)
  }

  func watchChanges(_ changed: @escaping @MainActor () -> Void) -> FocusWatch? {
    FocusWatch(snapshot: self, changed: changed)
  }

  func matches() -> Bool {
    guard !IsSecureEventInputEnabled(), AXIsProcessTrusted(),
      NSWorkspace.shared.frontmostApplication?.processIdentifier == app
    else {
      return false
    }
    let root = AXUIElementCreateApplication(app)
    AXUIElementSetMessagingTimeout(root, 0.15)
    guard let focused = Self.elementAttribute(root, kAXFocusedUIElementAttribute),
      matches(field: focused, window: Self.elementAttribute(root, kAXFocusedWindowAttribute))
    else { return false }
    AXUIElementSetMessagingTimeout(focused, 0.15)
    guard let role = axAttribute(focused, kAXRoleAttribute) as? String else { return false }
    return Self.isSafeInput(focused, role: role)
  }

  func matches(field currentField: AXUIElement, window currentWindow: AXUIElement?) -> Bool {
    guard let field, window == currentWindow else { return false }
    return CFEqual(field, currentField)
  }

  func expectedValue(afterInserting text: String) -> String? {
    guard strategy == .axVerified, matches(), let field,
      let original = axAttribute(field, kAXValueAttribute) as? String,
      let selection = axAttribute(field, kAXSelectedTextRangeAttribute),
      CFGetTypeID(selection) == AXValueGetTypeID()
    else { return nil }

    var range = CFRange()
    guard AXValueGetValue(selection as! AXValue, .cfRange, &range),
      range.location >= 0, range.length >= 0,
      range.location <= original.utf16.count,
      range.length <= original.utf16.count - range.location
    else { return nil }

    return (original as NSString).replacingCharacters(
      in: NSRange(location: range.location, length: range.length), with: text)
  }

  func verifyInsertion(expected: String?, insertedText: String) -> Bool {
    // Opaque terminals/editors can accept Cmd+V but cannot acknowledge insertion.
    // Keep the fallback clipboard and its restorable snapshot in that case.
    guard strategy == .axVerified, matches(), let field else { return false }
    guard let current = axAttribute(field, kAXValueAttribute) as? String else {
      return false
    }
    return Self.insertionMatches(current, expected: expected)
  }

  static func insertionMatches(_ current: String, expected: String?) -> Bool {
    guard let expected else { return false }
    return current.replacingOccurrences(of: "\r\n", with: "\n")
      == expected.replacingOccurrences(of: "\r\n", with: "\n")
  }

  func paste() -> Bool {
    guard !IsSecureEventInputEnabled(), let source = CGEventSource(stateID: .hidSystemState),
      let down = CGEvent(keyboardEventSource: source, virtualKey: 9, keyDown: true),
      let up = CGEvent(keyboardEventSource: source, virtualKey: 9, keyDown: false)
    else { return false }
    for event in [down, up] {
      event.flags = .maskCommand
      event.postToPid(app)
    }
    return true
  }
}

@MainActor
final class FocusWatch {
  private let snapshot: FocusSnapshot
  private let changed: @MainActor () -> Void
  private var observer: AXObserver?

  init?(snapshot: FocusSnapshot, changed: @escaping @MainActor () -> Void) {
    self.snapshot = snapshot
    self.changed = changed
    guard
      AXObserverCreate(
        snapshot.app,
        { _, element, name, context in
          guard let context else { return }
          MainActor.assumeIsolated {
            let watch = Unmanaged<FocusWatch>.fromOpaque(context).takeUnretainedValue()
            guard NSWorkspace.shared.frontmostApplication?.processIdentifier != getpid() else {
              return
            }
            let previous =
              name as String == kAXFocusedWindowChangedNotification
              ? watch.snapshot.window : watch.snapshot.field
            if let previous, CFEqual(previous, element) { return }
            // Some applications post on the application object instead of the new element.
            if axAttribute(element, kAXRoleAttribute) as? String == kAXApplicationRole,
              watch.snapshot.matches()
            {
              return
            }
            watch.changed()
          }
        }, &observer) == .success, let observer
    else { return nil }
    let app = AXUIElementCreateApplication(snapshot.app)
    for notification in [
      kAXFocusedWindowChangedNotification, kAXFocusedUIElementChangedNotification,
    ] {
      AXObserverAddNotification(
        observer, app, notification as CFString, Unmanaged.passUnretained(self).toOpaque())
    }
    CFRunLoopAddSource(CFRunLoopGetMain(), AXObserverGetRunLoopSource(observer), .commonModes)
  }

  isolated deinit {
    if let observer {
      CFRunLoopRemoveSource(CFRunLoopGetMain(), AXObserverGetRunLoopSource(observer), .commonModes)
    }
  }
}
