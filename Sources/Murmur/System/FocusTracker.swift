import AppKit
import Carbon
import os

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

/// Decoded slot from `AXUIElementCopyMultipleAttributeValues`, explicitly distinguishing
/// real values from `CFNull` and `AXValue(.axError)` wrappers so fail-closed checks never treat
/// an error object as a present attribute or map `.cannotComplete` to `false` (Gate 1 / Point 3).
enum AXBatchSlot {
  case value(CFTypeRef)
  case missing
  case error(AXError)

  var object: CFTypeRef? {
    if case .value(let ref) = self { return ref }
    return nil
  }

  var isSafeReadable: Bool {
    switch self {
    case .value, .missing:
      return true
    case .error(let err):
      return err == .noValue || err == .attributeUnsupported
    }
  }
}

/// Fetches multiple attributes from a SINGLE `AXUIElement` in one Mach IPC round-trip.
func axCopyMultipleAttributes(_ element: AXUIElement, _ names: [String]) -> [String: AXBatchSlot]? {
  let cfNames = names.map { $0 as CFString } as CFArray
  var rawValues: CFArray?
  let status = AXUIElementCopyMultipleAttributeValues(element, cfNames, [], &rawValues)
  guard status == .success, let values = rawValues else { return nil }
  let count = CFArrayGetCount(values)
  guard count == names.count else { return nil }

  var result = [String: AXBatchSlot](minimumCapacity: names.count)
  for i in 0..<count {
    let rawPtr = CFArrayGetValueAtIndex(values, i)
    guard let rawPtr else {
      result[names[i]] = .missing
      continue
    }
    let obj = Unmanaged<CFTypeRef>.fromOpaque(rawPtr).takeUnretainedValue()
    let typeID = CFGetTypeID(obj)
    if typeID == CFNullGetTypeID() {
      result[names[i]] = .missing
    } else if typeID == AXValueGetTypeID() {
      let axVal = obj as! AXValue
      if AXValueGetType(axVal) == .axError {
        var axErr = AXError.failure
        if AXValueGetValue(axVal, .axError, &axErr) {
          result[names[i]] = .error(axErr)
        } else {
          result[names[i]] = .error(.failure)
        }
      } else {
        result[names[i]] = .value(obj)
      }
    } else {
      result[names[i]] = .value(obj)
    }
  }
  return result
}

/// Pure in-memory press-edge focus credential locked synchronously inside `CGEventTap` with zero IPC
/// (Gate 1). If `observerFullySubscribed == false`, the session MUST NOT upgrade to auto-paste.
struct PressFocusCredential: Equatable, Sendable {
  let pid: pid_t
  let focusEventSeq: UInt64
  let observerFullySubscribed: Bool

  static let unavailable = PressFocusCredential(
    pid: 0, focusEventSeq: 0, observerFullySubscribed: false)
}

/// Lightweight pre-attached `AXObserver` on the active frontmost external app (Gate 1).
/// Tracks BOTH `kAXFocusedWindowChangedNotification` and `kAXFocusedUIElementChangedNotification`
/// return codes, advances `focusEventSeq` on EVERY frontmost PID change (including self-activation),
/// fences callbacks by per-attachment generation, and never masks notifications by current frontmost.
@MainActor
final class FrontmostFocusMonitor {
  private final class ObserverToken {
    weak var monitor: FrontmostFocusMonitor?
    let generation: UInt64

    init(monitor: FrontmostFocusMonitor, generation: UInt64) {
      self.monitor = monitor
      self.generation = generation
    }
  }

  private(set) var observedPid: pid_t = 0
  private(set) var focusEventSeq: UInt64 = 0
  private(set) var windowSubscribed = false
  private(set) var elementSubscribed = false
  private(set) var frontmostIsSelf = false
  private var attachmentGeneration: UInt64 = 0
  private var observer: AXObserver?
  private var activeToken: ObserverToken?

  var onFocusEvent: ((pid_t, UInt64) -> Void)?

  var bothNotificationsSubscribed: Bool {
    !frontmostIsSelf && observedPid > 0 && windowSubscribed && elementSubscribed
  }

  /// Pure in-memory read safe to invoke synchronously inside `CGEventTap` (zero IPC).
  func currentCredential() -> PressFocusCredential {
    guard !frontmostIsSelf, bothNotificationsSubscribed else {
      return .unavailable
    }
    return PressFocusCredential(
      pid: observedPid,
      focusEventSeq: focusEventSeq,
      observerFullySubscribed: true
    )
  }

  func handleApplicationActivated(pid: pid_t) {
    focusEventSeq &+= 1
    if pid == ProcessInfo.processInfo.processIdentifier {
      frontmostIsSelf = true
      detach()
      return
    }
    frontmostIsSelf = false
    attach(to: pid)
  }

  func attachToFrontmostIfAvailable() {
    guard AXIsProcessTrusted(),
      let front = NSWorkspace.shared.frontmostApplication
    else {
      frontmostIsSelf = false
      focusEventSeq &+= 1
      detach()
      return
    }
    let pid = front.processIdentifier
    if pid == ProcessInfo.processInfo.processIdentifier {
      frontmostIsSelf = true
      focusEventSeq &+= 1
      detach()
      return
    }
    frontmostIsSelf = false
    attach(to: pid)
  }

  func attach(to pid: pid_t) {
    guard pid > 0, pid != ProcessInfo.processInfo.processIdentifier else {
      frontmostIsSelf = (pid == ProcessInfo.processInfo.processIdentifier)
      focusEventSeq &+= 1
      detach()
      return
    }
    if !frontmostIsSelf && pid == observedPid && bothNotificationsSubscribed {
      return
    }
    detach()
    frontmostIsSelf = false
    focusEventSeq &+= 1
    attachmentGeneration &+= 1
    let gen = attachmentGeneration
    observedPid = pid

    guard AXIsProcessTrusted() else { return }

    var created: AXObserver?
    guard
      AXObserverCreate(
        pid,
        { _, _, _, context in
          guard let context else { return }
          MainActor.assumeIsolated {
            let token = Unmanaged<ObserverToken>.fromOpaque(context).takeUnretainedValue()
            token.monitor?.handleObservedNotification(generation: token.generation)
          }
        },
        &created
      ) == .success, let created
    else { return }

    let token = ObserverToken(monitor: self, generation: gen)
    let appElement = AXUIElementCreateApplication(pid)
    let ctx = Unmanaged.passUnretained(token).toOpaque()
    let winStatus = AXObserverAddNotification(
      created, appElement, kAXFocusedWindowChangedNotification as CFString, ctx)
    let elemStatus = AXObserverAddNotification(
      created, appElement, kAXFocusedUIElementChangedNotification as CFString, ctx)

    windowSubscribed = (winStatus == .success || winStatus == .notificationAlreadyRegistered)
    elementSubscribed = (elemStatus == .success || elemStatus == .notificationAlreadyRegistered)

    if windowSubscribed || elementSubscribed {
      observer = created
      activeToken = token
      CFRunLoopAddSource(CFRunLoopGetMain(), AXObserverGetRunLoopSource(created), .commonModes)
    }
  }

  func detach() {
    attachmentGeneration &+= 1
    if let observer {
      CFRunLoopRemoveSource(CFRunLoopGetMain(), AXObserverGetRunLoopSource(observer), .commonModes)
      self.observer = nil
    }
    if let oldToken = activeToken {
      oldToken.monitor = nil
      activeToken = nil
      // Keep oldToken alive through the current RunLoop turn in case a callback was already queued.
      DispatchQueue.main.async { _ = oldToken }
    }
    windowSubscribed = false
    elementSubscribed = false
    observedPid = 0
  }

  private func handleObservedNotification(generation: UInt64) {
    guard generation == attachmentGeneration else { return }
    // Unconditionally advance sequence on every delivered AX notification (never mask by
    // current frontmost app, repeated app-root elements, or A->B->A).
    focusEventSeq &+= 1
    onFocusEvent?(observedPid, focusEventSeq)
  }

  // MARK: - Deterministic Testing Hooks
  func configureForTesting(pid: pid_t, windowSubscribed: Bool, elementSubscribed: Bool) {
    detach()
    self.frontmostIsSelf = false
    self.observedPid = pid
    self.windowSubscribed = windowSubscribed
    self.elementSubscribed = elementSubscribed
    self.focusEventSeq &+= 1
  }

  func simulateFocusNotificationForTesting() {
    focusEventSeq &+= 1
    onFocusEvent?(observedPid, focusEventSeq)
  }

  isolated deinit {
    detach()
  }
}

enum FocusStrategy: Equatable, Sendable {
  /// Native AppKit / standard field where AXValue + AXSelectedTextRange verify insertion.
  case axVerified
  /// Modern Electron / Browser / Terminal / custom editor where Cmd+V inserts directly.
  case blindPaste
}

enum FocusMatchResult: Equatable, Sendable {
  case matched
  case confirmedLost
  case indeterminate
}

enum EarlyVerifyOutcome: Equatable, Sendable {
  case exactVerified
  case pending
  case focusLost
}

struct PreparedPasteTarget: Sendable {
  let previousValue: String?
  let expectedValue: String?
  /// True ONLY when `previousValue` and `expectedValue` are both known AND normalized values differ
  /// (so same-text replacement `"你好" -> "你好"` can never trigger early clipboard restore, Gate 2).
  let canEarlyRestoreOnExactMatch: Bool
}

/// Transfer box for passing a captured `FocusSnapshot` from the dedicated serial AX worker queue
/// back to `@MainActor` (only created on `axWorkerQueue` and consumed once on `@MainActor`).
struct CapturedFocusTransfer: @unchecked Sendable {
  let field: AXUIElement?
  let app: pid_t
  let bundleID: String?
  let strategy: FocusStrategy
  let window: AXUIElement?
}

@MainActor
struct FocusSnapshot {
  let field: AXUIElement?
  let app: pid_t
  let bundleID: String?
  let strategy: FocusStrategy
  var window: AXUIElement? = nil

  /// Dedicated serial queue for off-MainActor batched AX queries when pre-edge observation is active.
  nonisolated static let axWorkerQueue = DispatchQueue(
    label: "com.murmur.ax.worker", qos: .userInteractive)

  private nonisolated static let terminalBundleIDs: Set<String> = [
    "com.apple.Terminal",
    "com.googlecode.iterm2",
    "com.mitchellh.ghostty",
    "dev.warp.Warp-Stable",
    "io.alacritty",
    "com.github.wez.wezterm",
    "net.kovidgoyal.kitty",
    "co.zeit.hyper",
  ]

  private nonisolated static let modernEditorBundleIDs: Set<String> = [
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

  private nonisolated static let standardTextRoles: Set<String> = [
    "AXTextArea", "AXTextField", "AXComboBox", "AXSearchField",
  ]

  init(
    field: AXUIElement?,
    app: pid_t,
    bundleID: String?,
    strategy: FocusStrategy,
    window: AXUIElement? = nil
  ) {
    self.field = field
    self.app = app
    self.bundleID = bundleID
    self.strategy = strategy
    self.window = window
  }

  init(transfer: CapturedFocusTransfer) {
    self.field = transfer.field
    self.app = transfer.app
    self.bundleID = transfer.bundleID
    self.strategy = transfer.strategy
    self.window = transfer.window
  }

  static func current() -> FocusSnapshot? {
    guard AXIsProcessTrusted(), !IsSecureEventInputEnabled(),
      let frontApp = NSWorkspace.shared.frontmostApplication
    else { return nil }

    let pid = frontApp.processIdentifier
    if pid == ProcessInfo.processInfo.processIdentifier { return nil }
    guard let transfer = captureOnWorker(pid: pid, bundleID: frontApp.bundleIdentifier) else {
      return nil
    }
    return FocusSnapshot(transfer: transfer)
  }

  /// Off-MainActor batched AX capture for sessions with verified pre-edge observation (Gate 1).
  static func captureAsync(
    pid: pid_t,
    bundleID: String?,
    completion: @escaping @MainActor (FocusSnapshot?) -> Void
  ) {
    axWorkerQueue.async {
      let transfer = captureOnWorker(pid: pid, bundleID: bundleID)
      DispatchQueue.main.async {
        MainActor.assumeIsolated {
          completion(transfer.map(FocusSnapshot.init(transfer:)))
        }
      }
    }
  }

  private nonisolated static func captureOnWorker(pid: pid_t, bundleID: String?)
    -> CapturedFocusTransfer?
  {
    guard AXIsProcessTrusted(), !IsSecureEventInputEnabled() else { return nil }

    let axApp = AXUIElementCreateApplication(pid)
    AXUIElementSetMessagingTimeout(axApp, 0.15)

    // Batch focused element + focused window from application element.
    var field: AXUIElement?
    var window: AXUIElement?
    if let appBatch = axCopyMultipleAttributes(
      axApp, [kAXFocusedUIElementAttribute, kAXFocusedWindowAttribute])
    {
      field = asAXElement(appBatch[kAXFocusedUIElementAttribute]?.object)
      window = asAXElement(appBatch[kAXFocusedWindowAttribute]?.object)
    } else {
      field = elementAttribute(axApp, kAXFocusedUIElementAttribute)
      window = elementAttribute(axApp, kAXFocusedWindowAttribute)
    }

    // Wake Chromium / Electron accessibility trees when needed (safe no-op elsewhere).
    let initialRole = field.flatMap { axAttribute($0, kAXRoleAttribute) as? String }
    if initialRole == nil || initialRole == "AXWindow" {
      AXUIElementSetAttributeValue(axApp, "AXManualAccessibility" as CFString, kCFBooleanTrue)
      field = elementAttribute(axApp, kAXFocusedUIElementAttribute)
      if window == nil {
        window = elementAttribute(axApp, kAXFocusedWindowAttribute)
      }
    }

    guard let field else { return nil }
    AXUIElementSetMessagingTimeout(field, 0.15)

    // Single batched Mach IPC call for field classification & protection attributes (skip AXValue
    // until we know this is a native axVerified candidate, avoiding multi-MB document reads!).
    let fieldAttrNames = [
      kAXRoleAttribute,
      kAXSubroleAttribute,
      "AXProtectedContent",
      kAXEnabledAttribute,
      "AXEditable",
      "AXDOMClassList",
      "AXDOMIdentifier",
      kAXSelectedTextRangeAttribute,
    ]
    guard let batch = axCopyMultipleAttributes(field, fieldAttrNames) else {
      return nil
    }

    let role = (batch[kAXRoleAttribute]?.object as? String) ?? ""
    guard !role.isEmpty else { return nil }

    // Fail-closed protection check preserving exact `isSafeInput` semantics on AXError slots.
    let subroleSlot = batch[kAXSubroleAttribute] ?? .error(.failure)
    let protSlot = batch["AXProtectedContent"] ?? .error(.failure)
    guard subroleSlot.isSafeReadable, protSlot.isSafeReadable,
      !isProtected(
        role: role,
        subrole: subroleSlot.object as? String ?? "",
        protectedContent: (protSlot.object as? Bool) == true
      ),
      (batch[kAXEnabledAttribute]?.object as? Bool) != false
    else { return nil }

    let isStandardTextRole = standardTextRoles.contains(role)
    let editableFlag = (batch["AXEditable"]?.object as? Bool) == true
    let hasSelectionRange = batch[kAXSelectedTextRangeAttribute]?.object != nil
    let webContainer = role == "AXWebArea" || role == "AXGroup"
    let writableSelection = axIsSettable(field, kAXSelectedTextAttribute)
    let writableValue =
      (writableSelection || editableFlag) ? false : axIsSettable(field, kAXValueAttribute)

    if writableSelection || editableFlag
      || (writableValue && (isStandardTextRole || (webContainer && hasSelectionRange)))
    {
      // Short-circuit blind-paste classification BEFORE reading AXValue or walking ancestors!
      let knownBlindBundle = isKnownBlindBundle(bundleID)
      let hasDOM =
        batch["AXDOMClassList"]?.object != nil || batch["AXDOMIdentifier"]?.object != nil
      let isBlindEditor: Bool
      if knownBlindBundle || hasDOM {
        isBlindEditor = true
      } else if isStandardTextRole && hasSelectionRange {
        isBlindEditor = shouldUseBlindPaste(
          hasDOMAttributes: false,
          hasWebAreaAncestor: hasWebAreaAncestor(field),
          bundleID: bundleID
        )
      } else {
        isBlindEditor = true
      }

      if isBlindEditor {
        return CapturedFocusTransfer(
          field: field, app: pid, bundleID: bundleID, strategy: .blindPaste, window: window)
      }

      // Only native standard text candidates read AXValue to confirm readability.
      let readableValue = axAttribute(field, kAXValueAttribute) as? String
      let canVerify = readableValue != nil && hasSelectionRange && isStandardTextRole
      return CapturedFocusTransfer(
        field: field,
        app: pid,
        bundleID: bundleID,
        strategy: canVerify ? .axVerified : .blindPaste,
        window: window
      )
    }

    // Terminals and modern custom editors often focus a container around their text surface.
    if isKnownBlindBundle(bundleID) {
      let terminalArea = bundleID.map { terminalBundleIDs.contains($0) } == true && role == "AXTextArea"
      if terminalArea || ["AXGroup", "AXScrollArea", "AXLayoutArea"].contains(role),
        window != nil
      {
        return CapturedFocusTransfer(
          field: field, app: pid, bundleID: bundleID, strategy: .blindPaste, window: window)
      }
    }

    return nil
  }

  private nonisolated static func isKnownBlindBundle(_ bundleID: String?) -> Bool {
    guard let bundleID else { return false }
    return terminalBundleIDs.contains(bundleID)
      || modernEditorBundleIDs.contains(bundleID)
      || bundleID.hasPrefix("com.jetbrains.")
  }

  nonisolated static func shouldUseBlindPaste(
    hasDOMAttributes: Bool,
    hasWebAreaAncestor: Bool,
    bundleID: String?
  ) -> Bool {
    if hasDOMAttributes || hasWebAreaAncestor {
      return true
    }
    return isKnownBlindBundle(bundleID)
  }

  private nonisolated static func hasWebAreaAncestor(_ field: AXUIElement) -> Bool {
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

  nonisolated static func isProtected(role: String, subrole: String, protectedContent: Bool) -> Bool {
    protectedContent || role == "AXSecureTextField" || subrole == "AXSecureTextField"
  }

  private nonisolated static func isSafeInput(_ field: AXUIElement, role: String) -> Bool {
    if let batch = axCopyMultipleAttributes(field, [kAXSubroleAttribute, "AXProtectedContent"]) {
      let subroleSlot = batch[kAXSubroleAttribute] ?? .error(.failure)
      let protSlot = batch["AXProtectedContent"] ?? .error(.failure)
      return subroleSlot.isSafeReadable && protSlot.isSafeReadable
        && !isProtected(
          role: role,
          subrole: subroleSlot.object as? String ?? "",
          protectedContent: (protSlot.object as? Bool) == true
        )
    }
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

  private nonisolated static func asAXElement(_ obj: CFTypeRef?) -> AXUIElement? {
    guard let obj, CFGetTypeID(obj) == AXUIElementGetTypeID() else { return nil }
    return (obj as! AXUIElement)
  }

  private nonisolated static func elementAttribute(_ source: AXUIElement, _ attribute: String)
    -> AXUIElement?
  {
    asAXElement(axAttribute(source, attribute))
  }

  func watchChanges(_ changed: @escaping @MainActor () -> Void) -> FocusWatch? {
    FocusWatch(snapshot: self, changed: changed)
  }

  func matches(timeout: Float = 0.15) -> Bool {
    guard !IsSecureEventInputEnabled(), AXIsProcessTrusted(),
      NSWorkspace.shared.frontmostApplication?.processIdentifier == app
    else { return false }

    let root = AXUIElementCreateApplication(app)
    AXUIElementSetMessagingTimeout(root, timeout)

    let focused: AXUIElement?
    let currentWindow: AXUIElement?
    if let appBatch = axCopyMultipleAttributes(
      root, [kAXFocusedUIElementAttribute, kAXFocusedWindowAttribute])
    {
      focused = Self.asAXElement(appBatch[kAXFocusedUIElementAttribute]?.object)
      currentWindow = Self.asAXElement(appBatch[kAXFocusedWindowAttribute]?.object)
    } else {
      focused = Self.elementAttribute(root, kAXFocusedUIElementAttribute)
      currentWindow = Self.elementAttribute(root, kAXFocusedWindowAttribute)
    }

    guard let focused, matches(field: focused, window: currentWindow) else { return false }
    AXUIElementSetMessagingTimeout(focused, timeout)
    guard let batch = axCopyMultipleAttributes(
      focused, [kAXRoleAttribute, kAXSubroleAttribute, "AXProtectedContent"])
    else { return false }
    guard let role = batch[kAXRoleAttribute]?.object as? String else { return false }
    let subSlot = batch[kAXSubroleAttribute] ?? .error(.failure)
    let protSlot = batch["AXProtectedContent"] ?? .error(.failure)
    return subSlot.isSafeReadable && protSlot.isSafeReadable
      && !Self.isProtected(
        role: role,
        subrole: subSlot.object as? String ?? "",
        protectedContent: (protSlot.object as? Bool) == true
      )
  }

  func matches(field currentField: AXUIElement, window currentWindow: AXUIElement?) -> Bool {
    guard let field, window == currentWindow else { return false }
    return CFEqual(field, currentField)
  }

  func matchesAppAndWindow(timeout: Float = 0.15) -> Bool {
    guard !IsSecureEventInputEnabled(), AXIsProcessTrusted(),
      NSWorkspace.shared.frontmostApplication?.processIdentifier == app
    else { return false }
    let root = AXUIElementCreateApplication(app)
    AXUIElementSetMessagingTimeout(root, timeout)
    let currentWindow = Self.elementAttribute(root, kAXFocusedWindowAttribute)
    return window == currentWindow
  }

  /// Consolidated single pre-paste check + batched `(AXValue, AXSelectedTextRange)` read
  /// eliminating 3x redundant AX reads in `deliver()` (Gate 2).
  func prepareForPaste(inserting text: String) -> PreparedPasteTarget? {
    guard matches() else { return nil }
    guard strategy == .axVerified else {
      return PreparedPasteTarget(
        previousValue: nil, expectedValue: nil, canEarlyRestoreOnExactMatch: false)
    }
    guard let field,
      let batch = axCopyMultipleAttributes(field, [kAXValueAttribute, kAXSelectedTextRangeAttribute]),
      let original = batch[kAXValueAttribute]?.object as? String,
      let selection = batch[kAXSelectedTextRangeAttribute]?.object,
      CFGetTypeID(selection) == AXValueGetTypeID()
    else { return nil }

    var range = CFRange()
    guard AXValueGetValue(selection as! AXValue, .cfRange, &range),
      range.location >= 0, range.length >= 0,
      range.location <= original.utf16.count,
      range.length <= original.utf16.count - range.location
    else { return nil }

    let expected = (original as NSString).replacingCharacters(
      in: NSRange(location: range.location, length: range.length), with: text)
    let normPrev = original.replacingOccurrences(of: "\r\n", with: "\n")
    let normExpected = expected.replacingOccurrences(of: "\r\n", with: "\n")
    return PreparedPasteTarget(
      previousValue: original,
      expectedValue: expected,
      canEarlyRestoreOnExactMatch: normPrev != normExpected
    )
  }

  func currentAXValue() -> String? {
    guard strategy == .axVerified, let field else { return nil }
    return axAttribute(field, kAXValueAttribute) as? String
  }

  func expectedValue(afterInserting text: String) -> String? {
    prepareForPaste(inserting: text)?.expectedValue
  }

  /// Strong read-only early-restore probe for `.axVerified` (Gate 2):
  /// Succeeds ONLY when `previous != expected` AND `normalize(current) == normalize(expected)`.
  /// Distinguishes busy-app AX timeouts (`.indeterminate` -> `.pending`) from confirmed changes,
  /// and runs off `@MainActor` on `axWorkerQueue` bounded strictly by total `deadline`.
  func probeStrictExactInsertion(
    target: PreparedPasteTarget,
    timeout: Float
  ) -> EarlyVerifyOutcome {
    guard strategy == .axVerified, target.canEarlyRestoreOnExactMatch,
      let expected = target.expectedValue, let field
    else { return .pending }
    let deadline = ContinuousClock.now.advanced(by: .milliseconds(Int(max(10, timeout * 1000))))
    let frontPid = NSWorkspace.shared.frontmostApplication?.processIdentifier
    return Self.probeOnWorker(
      app: app,
      field: field,
      window: window,
      expected: expected,
      frontmostPid: frontPid,
      deadline: deadline
    )
  }

  /// Asynchronous off-MainActor progressive probe strictly bounded by `deadline` across every IPC
  /// step so a busy target app never blocks MainActor or causes premature clipboard restore (Gate 2).
  func probeStrictExactInsertionAsync(
    target: PreparedPasteTarget,
    deadline: ContinuousClock.Instant,
    completion: @escaping @MainActor (EarlyVerifyOutcome) -> Void
  ) {
    guard strategy == .axVerified, target.canEarlyRestoreOnExactMatch,
      let expected = target.expectedValue, let field
    else {
      completion(.pending)
      return
    }
    let app = self.app
    let window = self.window
    let frontPid = NSWorkspace.shared.frontmostApplication?.processIdentifier
    let box = CapturedFocusTransfer(
      field: field, app: app, bundleID: bundleID, strategy: strategy, window: window)

    Self.axWorkerQueue.async {
      let outcome = Self.probeOnWorker(
        app: box.app,
        field: box.field,
        window: box.window,
        expected: expected,
        frontmostPid: frontPid,
        deadline: deadline
      )
      DispatchQueue.main.async {
        MainActor.assumeIsolated {
          completion(outcome)
        }
      }
    }
  }

  private nonisolated static func remainingSeconds(until deadline: ContinuousClock.Instant) -> Double {
    let rem = ContinuousClock.now.duration(to: deadline)
    return Double(rem.components.seconds) + Double(rem.components.attoseconds) / 1e18
  }

  private nonisolated static func checkMatchOnWorker(
    app: pid_t,
    field: AXUIElement?,
    window: AXUIElement?,
    frontmostPid: pid_t?,
    deadline: ContinuousClock.Instant
  ) -> FocusMatchResult {
    guard !IsSecureEventInputEnabled(), AXIsProcessTrusted(), frontmostPid == app else {
      return .confirmedLost
    }
    guard let field else { return .confirmedLost }

    let rem1 = remainingSeconds(until: deadline)
    guard rem1 > 0.005 else { return .indeterminate }
    let root = AXUIElementCreateApplication(app)
    AXUIElementSetMessagingTimeout(root, Float(min(0.025, rem1)))

    guard
      let appBatch = axCopyMultipleAttributes(
        root, [kAXFocusedUIElementAttribute, kAXFocusedWindowAttribute])
    else {
      return .indeterminate
    }
    let focusedSlot = appBatch[kAXFocusedUIElementAttribute]
    let windowSlot = appBatch[kAXFocusedWindowAttribute]
    if case .error(.cannotComplete) = focusedSlot { return .indeterminate }
    if case .error(.cannotComplete) = windowSlot { return .indeterminate }

    guard let focused = asAXElement(focusedSlot?.object) else { return .indeterminate }
    let currentWindow = asAXElement(windowSlot?.object)
    let windowEqual: Bool = {
      switch (window, currentWindow) {
      case (nil, nil): return true
      case (let a?, let b?): return CFEqual(a, b)
      default: return false
      }
    }()
    guard windowEqual && CFEqual(field, focused) else { return .confirmedLost }

    let rem2 = remainingSeconds(until: deadline)
    guard rem2 > 0.005 else { return .indeterminate }
    AXUIElementSetMessagingTimeout(focused, Float(min(0.025, rem2)))
    guard
      let batch = axCopyMultipleAttributes(
        focused, [kAXRoleAttribute, kAXSubroleAttribute, "AXProtectedContent"])
    else { return .indeterminate }
    for slot in batch.values {
      if case .error(.cannotComplete) = slot { return .indeterminate }
    }
    guard let role = batch[kAXRoleAttribute]?.object as? String else { return .indeterminate }
    let subSlot = batch[kAXSubroleAttribute] ?? .error(.failure)
    let protSlot = batch["AXProtectedContent"] ?? .error(.failure)
    guard subSlot.isSafeReadable && protSlot.isSafeReadable else { return .indeterminate }
    if isProtected(
      role: role,
      subrole: subSlot.object as? String ?? "",
      protectedContent: (protSlot.object as? Bool) == true
    ) {
      return .confirmedLost
    }
    return .matched
  }

  private nonisolated static func probeOnWorker(
    app: pid_t,
    field: AXUIElement?,
    window: AXUIElement?,
    expected: String,
    frontmostPid: pid_t?,
    deadline: ContinuousClock.Instant
  ) -> EarlyVerifyOutcome {
    guard let field else { return .pending }
    let match = checkMatchOnWorker(
      app: app, field: field, window: window, frontmostPid: frontmostPid, deadline: deadline)
    guard match == .matched else {
      // Never early-restore clipboard without exact proof of paste (busy app / AX timeout /
      // transient focus check returns `.pending` so clipboard is held until the 160 ms window ends).
      return .pending
    }
    let rem3 = remainingSeconds(until: deadline)
    guard rem3 > 0.005 else { return .pending }
    AXUIElementSetMessagingTimeout(field, Float(min(0.025, rem3)))
    guard let current = axAttribute(field, kAXValueAttribute) as? String else { return .pending }
    let normCurrent = current.replacingOccurrences(of: "\r\n", with: "\n")
    let normExpected = expected.replacingOccurrences(of: "\r\n", with: "\n")
    return normCurrent == normExpected ? .exactVerified : .pending
  }

  /// Asynchronous off-MainActor final insertion verification strictly bounded by a single wall-clock
  /// `deadline` on `axWorkerQueue` so a busy target app never blocks `@MainActor` or stalls clipboard
  /// restoration at the end of the 160/200 ms compatibility window (Gate 2).
  func verifyInsertionAsync(
    expected: String?,
    previous: String? = nil,
    inserted: String? = nil,
    timeout: TimeInterval = 0.08,
    completion: @escaping @MainActor (Bool) -> Void
  ) {
    let frontPid = NSWorkspace.shared.frontmostApplication?.processIdentifier
    let box = CapturedFocusTransfer(
      field: field, app: app, bundleID: bundleID, strategy: strategy, window: window)
    let deadline = ContinuousClock.now.advanced(by: .milliseconds(Int(max(15, timeout * 1000))))

    Self.axWorkerQueue.async {
      let verified: Bool
      switch box.strategy {
      case .blindPaste:
        let match = Self.checkMatchOnWorker(
          app: box.app,
          field: box.field,
          window: box.window,
          frontmostPid: frontPid,
          deadline: deadline
        )
        if match == .matched {
          verified = true
        } else {
          // Fallback to bounded app+window check within remaining deadline budget.
          let rem = Self.remainingSeconds(until: deadline)
          if rem > 0.005, !IsSecureEventInputEnabled(), AXIsProcessTrusted(), frontPid == box.app {
            let root = AXUIElementCreateApplication(box.app)
            AXUIElementSetMessagingTimeout(root, Float(min(0.025, rem)))
            let currentWindow = Self.elementAttribute(root, kAXFocusedWindowAttribute)
            switch (box.window, currentWindow) {
            case (nil, nil): verified = true
            case (let a?, let b?): verified = CFEqual(a, b)
            default: verified = false
            }
          } else {
            verified = false
          }
        }

      case .axVerified:
        let match = Self.checkMatchOnWorker(
          app: box.app,
          field: box.field,
          window: box.window,
          frontmostPid: frontPid,
          deadline: deadline
        )
        let rem = Self.remainingSeconds(until: deadline)
        if match == .matched, let field = box.field, rem > 0.005 {
          AXUIElementSetMessagingTimeout(field, Float(min(0.03, rem)))
          if let current = axAttribute(field, kAXValueAttribute) as? String {
            verified = Self.insertionMatches(
              current, expected: expected, previous: previous, inserted: inserted)
          } else {
            verified = false
          }
        } else {
          verified = false
        }
      }

      DispatchQueue.main.async {
        MainActor.assumeIsolated {
          completion(verified)
        }
      }
    }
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

  nonisolated static func insertionMatches(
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
  private(set) var windowSubscribed: Bool = false
  private(set) var elementSubscribed: Bool = false

  /// True ONLY when BOTH window and focused-element notifications succeeded (Gate 1 / Point 3).
  var isFullySubscribed: Bool { windowSubscribed && elementSubscribed }

  init?(snapshot: FocusSnapshot, changed: @escaping @MainActor () -> Void) {
    self.snapshot = snapshot
    self.changed = changed
    guard
      AXObserverCreate(
        snapshot.app,
        { _, _, _, context in
          guard let context else { return }
          MainActor.assumeIsolated {
            let watch = Unmanaged<FocusWatch>.fromOpaque(context).takeUnretainedValue()
            // Unconditionally notify on any subscribed focus/window change (never mask A->B->A,
            // repeated app-root notifications, or notifications delivered while Murmur is frontmost, Gate 1).
            watch.changed()
          }
        }, &observer) == .success, let observer
    else { return nil }

    let app = AXUIElementCreateApplication(snapshot.app)
    let ctx = Unmanaged.passUnretained(self).toOpaque()
    let winStatus = AXObserverAddNotification(
      observer, app, kAXFocusedWindowChangedNotification as CFString, ctx)
    let elemStatus = AXObserverAddNotification(
      observer, app, kAXFocusedUIElementChangedNotification as CFString, ctx)
    let winOK = (winStatus == .success || winStatus == .notificationAlreadyRegistered)
    let elemOK = (elemStatus == .success || elemStatus == .notificationAlreadyRegistered)
    guard winOK || elemOK else {
      self.observer = nil
      return nil
    }
    self.windowSubscribed = winOK
    self.elementSubscribed = elemOK
    CFRunLoopAddSource(CFRunLoopGetMain(), AXObserverGetRunLoopSource(observer), .commonModes)
  }

  isolated deinit {
    if let observer {
      CFRunLoopRemoveSource(CFRunLoopGetMain(), AXObserverGetRunLoopSource(observer), .commonModes)
    }
  }
}
