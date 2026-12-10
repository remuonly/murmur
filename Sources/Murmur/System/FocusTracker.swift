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

enum FocusStrategy: Equatable, Sendable {
  /// Native AppKit / standard field where AXValue + AXSelectedTextRange verify insertion.
  case axVerified
  /// Modern Electron / Browser / Terminal / custom editor where Cmd+V inserts directly.
  case blindPaste
}

@MainActor
struct FocusSnapshot {
  let field: AXUIElement?
  let app: pid_t
  let bundleID: String?
  let strategy: FocusStrategy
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
    "com.electron.lark",
    "com.bytedance.lark",
    "com.tencent.xinWeChat",
    "ru.keepcoder.Telegram",
  ]

  static func current() -> FocusSnapshot? {
    guard AXIsProcessTrusted(), !IsSecureEventInputEnabled(),
      let frontApp = NSWorkspace.shared.frontmostApplication
    else { return nil }

    let pid = frontApp.processIdentifier
    if pid == ProcessInfo.processInfo.processIdentifier { return nil }

    let bundleID = frontApp.bundleIdentifier
    let axApp = AXUIElementCreateApplication(pid)
    AXUIElementSetMessagingTimeout(axApp, 0.15)

    // Wake Chromium / Electron accessibility trees when needed (safe no-op elsewhere).
    var field = elementAttribute(axApp, kAXFocusedUIElementAttribute)
    let initialRole = field.flatMap { axAttribute($0, kAXRoleAttribute) as? String }
    if initialRole == nil || initialRole == "AXWindow" {
      AXUIElementSetAttributeValue(axApp, "AXManualAccessibility" as CFString, kCFBooleanTrue)
      field = elementAttribute(axApp, kAXFocusedUIElementAttribute)
    }
    let window = elementAttribute(axApp, kAXFocusedWindowAttribute)

    guard let field else { return nil }
    AXUIElementSetMessagingTimeout(field, 0.15)

    let role = axAttribute(field, kAXRoleAttribute) as? String ?? ""
    guard !role.isEmpty, isSafeInput(field, role: role),
      axAttribute(field, kAXEnabledAttribute) as? Bool != false
    else { return nil }

    let standardTextRoles = ["AXTextArea", "AXTextField", "AXComboBox", "AXSearchField"]
    let isStandardTextRole = standardTextRoles.contains(role)
    let writableSelection = axIsSettable(field, kAXSelectedTextAttribute)
    let writableValue = axIsSettable(field, kAXValueAttribute)
    let editableFlag = (axAttribute(field, "AXEditable") as? Bool) == true
    let hasSelectionRange = axAttribute(field, kAXSelectedTextRangeAttribute) != nil
    let webContainer = role == "AXWebArea" || role == "AXGroup"

    if writableSelection || editableFlag
      || (writableValue && (isStandardTextRole || (webContainer && hasSelectionRange)))
    {
      let readableValue = axAttribute(field, kAXValueAttribute) as? String
      let isBlindEditor = shouldUseBlindPaste(
        hasDOMAttributes: hasDOMAttributes(field),
        hasWebAreaAncestor: hasWebAreaAncestor(field),
        bundleID: bundleID
      )
      let canVerify = readableValue != nil && hasSelectionRange && isStandardTextRole && !isBlindEditor
      return FocusSnapshot(
        field: field,
        app: pid,
        bundleID: bundleID,
        strategy: canVerify ? .axVerified : .blindPaste,
        window: window
      )
    }

    // Terminals and modern custom editors often focus a container around their text surface.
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
          window: window
        )
      }
    }

    return nil
  }

  static func shouldUseBlindPaste(
    hasDOMAttributes: Bool,
    hasWebAreaAncestor: Bool,
    bundleID: String?
  ) -> Bool {
    if hasDOMAttributes || hasWebAreaAncestor {
      return true
    }
    if let bundleID {
      if terminalBundleIDs.contains(bundleID)
        || modernEditorBundleIDs.contains(bundleID)
        || bundleID.hasPrefix("com.jetbrains.")
      {
        return true
      }
    }
    return false
  }

  private static func hasDOMAttributes(_ field: AXUIElement) -> Bool {
    axAttribute(field, "AXDOMClassList") != nil || axAttribute(field, "AXDOMIdentifier") != nil
  }

  private static func hasWebAreaAncestor(_ field: AXUIElement) -> Bool {
    var cursor: AXUIElement? = field
    for _ in 0..<8 {
      guard let parent = cursor.flatMap({ elementAttribute($0, kAXParentAttribute) }) else {
        return false
      }
      if (axAttribute(parent, kAXRoleAttribute) as? String) == "AXWebArea" {
        return true
      }
      cursor = parent
    }
    return false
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
        role: role,
        subrole: subrole as? String ?? "",
        protectedContent: protectedContent as? Bool == true
      )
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
    else { return false }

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

  func matchesAppAndWindow() -> Bool {
    guard !IsSecureEventInputEnabled(), AXIsProcessTrusted(),
      NSWorkspace.shared.frontmostApplication?.processIdentifier == app
    else { return false }
    let root = AXUIElementCreateApplication(app)
    AXUIElementSetMessagingTimeout(root, 0.15)
    let currentWindow = Self.elementAttribute(root, kAXFocusedWindowAttribute)
    return window == currentWindow
  }

  func currentAXValue() -> String? {
    guard strategy == .axVerified, let field else { return nil }
    return axAttribute(field, kAXValueAttribute) as? String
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

  /// For `.axVerified` fields, verifies AXValue update (with placeholder/newline resilience).
  /// For `.blindPaste` (Electron / Web / ProseMirror / Cursor / Terminal), trusts paste as long
  /// as focus remained in the same target app/window without Secure Input.
  func verifyInsertion(
    expected: String?,
    previous: String? = nil,
    inserted: String? = nil
  ) -> Bool {
    switch strategy {
    case .blindPaste:
      return matches() || matchesAppAndWindow()
    case .axVerified:
      guard matches(), let field, let current = axAttribute(field, kAXValueAttribute) as? String
      else { return false }
      return Self.insertionMatches(
        current, expected: expected, previous: previous, inserted: inserted)
    }
  }

  static func insertionMatches(
    _ current: String,
    expected: String?,
    previous: String? = nil,
    inserted: String? = nil
  ) -> Bool {
    guard let expected else { return false }
    let normCurrent = current.replacingOccurrences(of: "\r\n", with: "\n")
    let normExpected = expected.replacingOccurrences(of: "\r\n", with: "\n")
    if normCurrent == normExpected {
      return true
    }
    if let previous, let inserted, !inserted.isEmpty {
      let normPrevious = previous.replacingOccurrences(of: "\r\n", with: "\n")
      let normInserted = inserted.replacingOccurrences(of: "\r\n", with: "\n")
      if normCurrent != normPrevious && normCurrent.contains(normInserted) {
        return true
      }
    }
    return false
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
