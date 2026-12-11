import Foundation
import os

enum MurmurLog {
  private static let osLog = Logger(subsystem: "com.murmur.app", category: "runtime")
  private static let maxBytes: UInt64 = 512 * 1024
  private static let maxPendingWrites = 128

  private static let ioQueue = DispatchQueue(label: "com.murmur.log", qos: .utility)

  /// Queue-owned formatter (strictly accessed only on `ioQueue`).
  private final class FormatterBox: @unchecked Sendable {
    let formatter = ISO8601DateFormatter()
  }
  private static let formatterBox = FormatterBox()

  private static let pendingLock = OSAllocatedUnfairLock(initialState: 0)
  private struct DiskObserverState: @unchecked Sendable {
    var nextToken: UInt64 = 0
    var observers: [UInt64: @Sendable (String) -> Void] = [:]
  }
  private static let diskObservers = OSAllocatedUnfairLock(initialState: DiskObserverState())

  static var logFileURL: URL {
    let base = FileManager.default.homeDirectoryForCurrentUser
      .appendingPathComponent("Library/Logs/Murmur", isDirectory: true)
    return base.appendingPathComponent("murmur.log")
  }

  /// Registers a test-only observer for formatted lines entering the disk writer queue without
  /// writing to ~/Library/Logs (safe under parallel Swift Testing execution).
  @discardableResult
  static func addTestDiskLineObserver(_ observer: @escaping @Sendable (String) -> Void) -> UInt64 {
    diskObservers.withLock { s in
      s.nextToken &+= 1
      let tok = s.nextToken
      s.observers[tok] = observer
      return tok
    }
  }

  static func removeTestDiskLineObserver(_ token: UInt64) {
    _ = diskObservers.withLock { s in
      s.observers.removeValue(forKey: token)
    }
  }

  /// Strips control characters and enforces an ASCII-safe allowlist for structured event codes.
  static func sanitizeCode(_ raw: String) -> String {
    let allowed = raw.unicodeScalars.filter { scalar in
      (scalar >= "a" && scalar <= "z")
        || (scalar >= "A" && scalar <= "Z")
        || (scalar >= "0" && scalar <= "9")
        || scalar == "_" || scalar == "-" || scalar == "." || scalar == ":" || scalar == "="
        || scalar == " " || scalar == "[" || scalar == "]"
    }
    let cleaned = String(String.UnicodeScalarView(allowed))
      .trimmingCharacters(in: .whitespacesAndNewlines)
    if cleaned.isEmpty { return "unknown" }
    return cleaned.count > 160 ? String(cleaned.prefix(160)) : cleaned
  }

  /// Logs a structured, allowlisted informational event (never pass raw server bodies, URLs,
  /// transcripts, or API keys).
  static func info(_ message: String) {
    let safe = sanitizeCode(message)
    osLog.info("\(safe, privacy: .public)")
    enqueueAppend(level: "INFO", message: safe)
  }

  /// Logs a structured, allowlisted error code/event (never pass raw provider responses,
  /// arbitrary `error.localizedDescription`, URLs, transcripts, or secrets).
  static func error(_ code: String) {
    let safe = sanitizeCode(code)
    osLog.error("\(safe, privacy: .public)")
    enqueueAppend(level: "ERROR", message: safe)
  }

  /// Drains pending asynchronous file writes cleanly (e.g., on `applicationWillTerminate`).
  static func flush() {
    ioQueue.sync {}
  }

  private static func enqueueAppend(level: String, message: String) {
    let activeObservers = diskObservers.withLock { Array($0.observers.values) }
    let isTestEnv =
      ProcessInfo.processInfo.environment["XCTestConfigurationFilePath"] != nil
      || ProcessInfo.processInfo.environment["SWIFT_TESTING"] != nil
    if isTestEnv && activeObservers.isEmpty {
      return
    }

    let admitted = pendingLock.withLock { count -> Bool in
      guard count < maxPendingWrites else { return false }
      count += 1
      return true
    }
    guard admitted else { return }

    let now = Date()
    ioQueue.async {
      defer {
        pendingLock.withLock { count in
          count = max(0, count - 1)
        }
      }
      let timestamp = formatterBox.formatter.string(from: now)
      let line = "[\(timestamp)] [\(level)] \(message)\n"
      if !activeObservers.isEmpty {
        for observer in activeObservers {
          observer(line)
        }
        return
      }
      if !isTestEnv {
        writeLine(line)
      }
    }
  }

  private static func writeLine(_ line: String) {
    let url = logFileURL
    let fm = FileManager.default
    let dir = url.deletingLastPathComponent()
    try? fm.createDirectory(at: dir, withIntermediateDirectories: true)

    if let attrs = try? fm.attributesOfItem(atPath: url.path),
      let size = attrs[.size] as? UInt64,
      size > maxBytes
    {
      try? Data().write(to: url)
    }

    guard let data = line.data(using: .utf8) else { return }

    if fm.fileExists(atPath: url.path) {
      if let handle = try? FileHandle(forWritingTo: url) {
        _ = try? handle.seekToEnd()
        try? handle.write(contentsOf: data)
        try? handle.close()
      }
    } else {
      try? data.write(to: url, options: .atomic)
    }
  }
}
