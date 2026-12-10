import Foundation
import os

enum MurmurLog {
  private static let osLog = Logger(subsystem: "com.murmur.app", category: "runtime")
  private static let maxBytes: UInt64 = 512 * 1024

  static var logFileURL: URL {
    let base = FileManager.default.homeDirectoryForCurrentUser
      .appendingPathComponent("Library/Logs/Murmur", isDirectory: true)
    return base.appendingPathComponent("murmur.log")
  }

  static func info(_ message: String) {
    osLog.info("\(message, privacy: .public)")
    append(level: "INFO", message: message)
  }

  static func error(_ message: String) {
    osLog.error("\(message, privacy: .public)")
    append(level: "ERROR", message: message)
  }

  private static func append(level: String, message: String) {
    // Avoid writing files while running unit tests unless explicitly opted in.
    if ProcessInfo.processInfo.environment["XCTestConfigurationFilePath"] != nil
      || ProcessInfo.processInfo.environment["SWIFT_TESTING"] != nil
    {
      return
    }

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

    let timestamp = ISO8601DateFormatter().string(from: Date())
    let line = "[\(timestamp)] [\(level)] \(message)\n"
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
