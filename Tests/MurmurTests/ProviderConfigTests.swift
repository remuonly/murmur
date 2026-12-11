import AppKit
import Foundation
import Testing

@testable import Murmur

@Suite("JSON Config Store & Hot Reload")
@MainActor
struct ProviderConfigTests {
  @Test("Template creation enforces 0600 permissions and loads default presets")
  func templateCreationAndDefaults() throws {
    let dir = FileManager.default.temporaryDirectory
      .appendingPathComponent("murmur-cfg-\(UUID().uuidString)", isDirectory: true)
    defer { try? FileManager.default.removeItem(at: dir) }
    let fileURL = dir.appendingPathComponent("config.json")

    let store = ConfigStore(
      fileURL: fileURL,
      environment: ["GEMINI_API_KEY": "env-gem-123"],
      createTemplateIfMissing: true
    )

    #expect(FileManager.default.fileExists(atPath: fileURL.path))
    let attrs = try FileManager.default.attributesOfItem(atPath: fileURL.path)
    let perms = attrs[.posixPermissions] as? NSNumber
    #expect(perms?.intValue == 0o600)

    #expect(store.activeProvider == .gemini)
    #expect(store.activeModel == "gemini-transcribe-live-1")
    #expect(store.activeAPIKey == "env-gem-123")
    #expect(store.model(for: .openai) == "gpt-live-transcribe")
    #expect(store.soundEnabled == true)
    #expect(store.inputDeviceQuery == nil)
    #expect(store.launchAtLogin == false)
    #expect(store.lastError == nil)
  }

  @Test("Minimal 4-line JSON fills defaults and expands $ENV_VAR / ${ENV_VAR}")
  func minimalJSONAndEnvExpansion() throws {
    let dir = FileManager.default.temporaryDirectory
      .appendingPathComponent("murmur-cfg-\(UUID().uuidString)", isDirectory: true)
    try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: dir) }
    let fileURL = dir.appendingPathComponent("config.json")

    let minimal = """
      {
        "provider": "openai",
        "openai": {
          "api_key": "${MY_OPENAI_KEY}"
        },
        "audio": {
          "input_device": "Shure MV7",
          "sound_effects": false
        }
      }
      """
    try minimal.write(to: fileURL, atomically: true, encoding: .utf8)

    let store = ConfigStore(
      fileURL: fileURL,
      environment: ["MY_OPENAI_KEY": "sk-from-env"],
      createTemplateIfMissing: false
    )
    #expect(store.activeProvider == .openai)
    #expect(store.activeModel == "gpt-live-transcribe")
    #expect(store.activeAPIKey == "sk-from-env")
    #expect(store.soundEnabled == false)
    #expect(store.inputDeviceQuery == "Shure MV7")
    #expect(store.lastError == nil)
  }

  @Test("Invalid JSON keeps last valid config and reports error cleanly until fixed")
  func invalidJSONPreservesLastValidConfig() throws {
    let dir = FileManager.default.temporaryDirectory
      .appendingPathComponent("murmur-cfg-\(UUID().uuidString)", isDirectory: true)
    try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: dir) }
    let fileURL = dir.appendingPathComponent("config.json")

    let valid = """
      {
        "provider": "openai",
        "openai": { "api_key": "sk-valid", "model": "gpt-4o-transcribe" }
      }
      """
    try valid.write(to: fileURL, atomically: true, encoding: .utf8)

    let store = ConfigStore(fileURL: fileURL, environment: [:], createTemplateIfMissing: false)
    #expect(store.activeProvider == .openai)
    #expect(store.activeModel == "gpt-4o-transcribe")
    #expect(store.lastError == nil)

    // Corrupt JSON
    try "{ broken json".write(to: fileURL, atomically: true, encoding: .utf8)
    #expect(!store.reload(notify: true))
    #expect(store.lastError != nil)
    // Last valid settings remain intact
    #expect(store.activeProvider == .openai)
    #expect(store.activeModel == "gpt-4o-transcribe")
    #expect(store.activeAPIKey == "sk-valid")

    // Repair JSON
    let repaired = """
      {
        "provider": "gemini",
        "gemini": { "api_key": "gem-repaired" }
      }
      """
    try repaired.write(to: fileURL, atomically: true, encoding: .utf8)
    #expect(store.reload(notify: true))
    #expect(store.lastError == nil)
    #expect(store.activeProvider == .gemini)
    #expect(store.activeAPIKey == "gem-repaired")
  }

  @Test("Directory watcher hot-reloads atomic replace saves automatically")
  func hotReloadOnAtomicSave() async throws {
    let dir = FileManager.default.temporaryDirectory
      .appendingPathComponent("murmur-cfg-\(UUID().uuidString)", isDirectory: true)
    try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: dir) }
    let fileURL = dir.appendingPathComponent("config.json")

    try #"{"provider":"gemini","gemini":{"api_key":"k1"}}"#.write(
      to: fileURL, atomically: true, encoding: .utf8)

    let store = ConfigStore(fileURL: fileURL, environment: [:], createTemplateIfMissing: false)
    var reloadCount = 0
    store.onReload = { reloadCount += 1 }
    store.startWatching()
    defer { store.stopWatching() }

    #expect(store.activeAPIKey == "k1")

    // Atomic rename write (same pattern as vim / VS Code / Zed)
    try #"{"provider":"openai","openai":{"api_key":"k2"}}"#.write(
      to: fileURL, atomically: true, encoding: .utf8)

    for _ in 0..<40 where store.activeProvider != .openai {
      try await Task.sleep(for: .milliseconds(30))
    }
    #expect(store.activeProvider == .openai)
    #expect(store.activeAPIKey == "k2")
    #expect(reloadCount >= 1)

    // In-place truncation & overwrite on the exact same inode (echo > / nano / TextEdit)
    let handle = try FileHandle(forWritingTo: fileURL)
    try handle.truncate(atOffset: 0)
    try handle.write(contentsOf: Data(#"{"provider":"gemini","gemini":{"api_key":"k3-inplace"}}"#.utf8))
    try handle.close()

    for _ in 0..<40 where store.activeAPIKey != "k3-inplace" {
      try await Task.sleep(for: .milliseconds(30))
    }
    #expect(store.activeProvider == .gemini)
    #expect(store.activeAPIKey == "k3-inplace")
  }

  @Test("AppVersion SemVer ordering, GitHub Release parsing, and signing continuity guards")
  func versionUpdateAndSigningContinuity() throws {
    let v0111 = try #require(AppVersion(string: "0.1.11"))
    let v0112 = try #require(AppVersion(string: "0.1.12"))
    let v0113 = try #require(AppVersion(string: "v0.1.13"))
    let v020 = try #require(AppVersion(string: "v0.2.0"))
    #expect(v0111 < v0112)
    #expect(v0112 < v0113)
    #expect(v0113 < v020)
    #expect(AppVersion(string: "0.2") == v020)

    let releaseJSON = Data(
      """
      {
        "tag_name": "v0.1.13",
        "html_url": "https://github.com/remuonly/murmur/releases/tag/v0.1.13",
        "body": "Faster launch and bug fixes",
        "assets": [
          {
            "name": "Murmur-v0.1.13.zip",
            "browser_download_url": "https://github.com/remuonly/murmur/releases/download/v0.1.13/Murmur-v0.1.13.zip"
          },
          {
            "name": "Murmur-v0.1.13.zip.sha256",
            "browser_download_url": "https://github.com/remuonly/murmur/releases/download/v0.1.13/Murmur-v0.1.13.zip.sha256"
          }
        ]
      }
      """.utf8
    )

    let available = try #require(
      try AppUpdater.parseLatestRelease(data: releaseJSON, currentVersion: v0112))
    #expect(available.version == AppVersion(major: 0, minor: 1, patch: 13))
    #expect(available.downloadURL.lastPathComponent == "Murmur-v0.1.13.zip")
    #expect(available.sha256URL?.lastPathComponent == "Murmur-v0.1.13.zip.sha256")

    // Already on v0.1.13 → returns nil (up to date)
    let upToDate = try AppUpdater.parseLatestRelease(
      data: releaseJSON, currentVersion: AppVersion(major: 0, minor: 1, patch: 13))
    #expect(upToDate == nil)

    // SHA-256 parsing
    let sha = AppUpdater.parseSHA256Text(
      "e3b0c44298fc1c149afbf4c8996fb92427ae41e4649b934ca495991b7852b855  Murmur-v0.1.13.zip\n")
    #expect(sha == "e3b0c44298fc1c149afbf4c8996fb92427ae41e4649b934ca495991b7852b855")

    // Designated Requirement signing continuity: prevents silent TCC permission resets
    let certA =
      #"identifier "app.murmur.dictation" and certificate leaf = H"aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa""#
    let certB =
      #"identifier "app.murmur.dictation" and certificate leaf = H"bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb""#
    let adHoc = #"cdhash H"1234567890abcdef1234567890abcdef12345678""#

    #expect(AppUpdater.signingContinuityMatches(currentRequirement: certA, stagedRequirement: certA))
    #expect(!AppUpdater.signingContinuityMatches(currentRequirement: certA, stagedRequirement: certB))
    #expect(!AppUpdater.signingContinuityMatches(currentRequirement: certA, stagedRequirement: nil))
    #expect(!AppUpdater.signingContinuityMatches(currentRequirement: nil, stagedRequirement: certA))
    #expect(AppUpdater.signingContinuityMatches(currentRequirement: adHoc, stagedRequirement: certA))
    #expect(!AppUpdater.signingContinuityMatches(currentRequirement: adHoc, stagedRequirement: adHoc))

    // Trusted HTTPS download origin checks
    #expect(
      AppUpdater.isTrustedDownloadURL(
        URL(string: "https://github.com/remuonly/murmur/releases/download/v0.1.14/Murmur-v0.1.14.zip")!
      ))
    #expect(
      AppUpdater.isTrustedDownloadURL(
        URL(string: "https://objects.githubusercontent.com/github-production-release-asset/123")!))
    #expect(
      !AppUpdater.isTrustedDownloadURL(
        URL(string: "http://github.com/remuonly/murmur/releases/download/v0.1.14/Murmur.zip")!))
    #expect(
      !AppUpdater.isTrustedDownloadURL(URL(string: "https://evil.example.com/Murmur.zip")!))

    // Rate-limit-free web latest tag parsing (JSON body + redirect URL + empty releases page)
    #expect(
      AppUpdater.parseWebLatestReleaseTag(
        data: Data(#"{"id":1,"tag_name":"v0.1.14"}"#.utf8),
        finalURL: URL(string: "https://github.com/remuonly/murmur/releases/tag/v0.1.14")
      ) == "v0.1.14"
    )
    #expect(
      AppUpdater.parseWebLatestReleaseTag(
        data: Data(),
        finalURL: URL(string: "https://github.com/remuonly/murmur/releases/tag/v0.1.15")
      ) == "v0.1.15"
    )
    #expect(
      AppUpdater.parseWebLatestReleaseTag(
        data: Data("<html></html>".utf8),
        finalURL: URL(string: "https://github.com/remuonly/murmur/releases")
      ) == nil
    )

    let fallback = try #require(
      AppUpdater.makeWebFallbackRelease(
        repoSlug: "remuonly/murmur",
        tagName: "v0.1.14",
        version: AppVersion(major: 0, minor: 1, patch: 14)
      )
    )
    #expect(
      fallback.downloadURL.absoluteString
        == "https://github.com/remuonly/murmur/releases/download/v0.1.14/Murmur-v0.1.14.zip"
    )
    #expect(
      fallback.sha256URL?.absoluteString
        == "https://github.com/remuonly/murmur/releases/download/v0.1.14/Murmur-v0.1.14.zip.sha256"
    )
  }

  @Test("Updater bypasses api.github.com 403 rate limits via github.com/releases/latest")
  @MainActor
  func updaterWebFallbackBypassesRateLimit() async throws {
    let updater = AppUpdater(
      repo: "remuonly/murmur",
      currentVersion: AppVersion(major: 0, minor: 1, patch: 12)
    ) { request in
      let url = try #require(request.url)
      if url.host == "github.com" {
        let finalURL = URL(string: "https://github.com/remuonly/murmur/releases/tag/v0.1.14")!
        let resp = HTTPURLResponse(
          url: finalURL, statusCode: 200, httpVersion: nil, headerFields: nil)!
        return (Data(#"{"tag_name":"v0.1.14"}"#.utf8), resp)
      }
      // Simulate api.github.com shared-IP 403 rate limit
      let resp = HTTPURLResponse(
        url: url,
        statusCode: 403,
        httpVersion: nil,
        headerFields: ["X-RateLimit-Remaining": "0"]
      )!
      return (Data(#"{"message":"API rate limit exceeded"}"#.utf8), resp)
    }

    updater.checkForUpdates(userInitiated: false)
    for _ in 0..<40 where updater.isBusy {
      try await Task.sleep(for: .milliseconds(25))
    }

    let release = try #require(updater.availableRelease)
    #expect(release.version == AppVersion(major: 0, minor: 1, patch: 14))
    #expect(release.downloadURL.lastPathComponent == "Murmur-v0.1.14.zip")
  }

  @Test("Custom base_url normalizes HTTP/WS schemes and endpoints for Gemini & OpenAI")
  func endpointResolverNormalization() {
    #expect(
      EndpointResolver.resolve(customBaseURL: "", for: .gemini).absoluteString
        == GeminiTranscriber.defaultEndpoint
    )
    #expect(
      EndpointResolver.resolve(customBaseURL: "https://proxy.example.com", for: .gemini)
        .absoluteString
        == "wss://proxy.example.com/ws/google.ai.generativelanguage.v1beta.GenerativeService.BidiGenerateContent"
    )
    #expect(
      EndpointResolver.resolve(customBaseURL: "https://api.my-gateway.dev/v1", for: .openai)
        .absoluteString
        == "wss://api.my-gateway.dev/v1/realtime?intent=transcription"
    )
    #expect(
      EndpointResolver.resolve(customBaseURL: "http://127.0.0.1:8080", for: .openai)
        .absoluteString
        == "ws://127.0.0.1:8080/v1/realtime?intent=transcription"
    )
    #expect(
      EndpointResolver.resolve(customBaseURL: "http://localhost:8080", for: .gemini)
        .absoluteString
        == "ws://localhost:8080/ws/google.ai.generativelanguage.v1beta.GenerativeService.BidiGenerateContent"
    )

    // Remote plaintext http/ws, malformed URLs, and userinfo MUST fail validation (no silent fallback)
    if case .success = EndpointResolver.resolveValidated(
      customBaseURL: "http://proxy.example.com", for: .gemini)
    {
      Issue.record("Remote http:// base_url must be rejected")
    }
    if case .success = EndpointResolver.resolveValidated(
      customBaseURL: "ws://proxy.example.com/v1/realtime", for: .openai)
    {
      Issue.record("Remote ws:// base_url must be rejected")
    }
    if case .success = EndpointResolver.resolveValidated(
      customBaseURL: "https://user:pass@proxy.example.com", for: .gemini)
    {
      Issue.record("base_url with embedded credentials must be rejected")
    }
    if case .success = EndpointResolver.resolveValidated(
      customBaseURL: "not-a-valid-url", for: .openai)
    {
      Issue.record("Malformed base_url must be rejected")
    }
  }

  @Test("ConfigStore rejects remote plaintext base_url and surfaces config error without fallback")
  func configStoreRejectsPlaintextRemoteBaseURL() throws {
    let dir = FileManager.default.temporaryDirectory
      .appendingPathComponent("murmur-cfg-\(UUID().uuidString)", isDirectory: true)
    try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: dir) }
    let fileURL = dir.appendingPathComponent("config.json")

    let invalidEndpointJSON = """
      {
        "provider": "gemini",
        "gemini": {
          "api_key": "proxy-secret",
          "base_url": "http://insecure.proxy.example"
        }
      }
      """
    try invalidEndpointJSON.write(to: fileURL, atomically: true, encoding: .utf8)

    let store = ConfigStore(fileURL: fileURL, environment: [:], createTemplateIfMissing: false)
    #expect(store.lastError != nil)
    #expect(store.activeAPIKey != "proxy-secret")
  }

  @Test(
    "Live provider integration when MURMUR_GEMINI_FIXTURE or MURMUR_OPENAI_FIXTURE is set",
    .enabled(
      if: ProcessInfo.processInfo.environment["MURMUR_GEMINI_FIXTURE"] != nil
        || ProcessInfo.processInfo.environment["MURMUR_OPENAI_FIXTURE"] != nil
    )
  )
  func liveProviderIntegration() async throws {
    let env = ProcessInfo.processInfo.environment
    let target: (TranscriberProvider, String)? =
      env["MURMUR_GEMINI_FIXTURE"].map { (.gemini, $0) }
      ?? env["MURMUR_OPENAI_FIXTURE"].map { (.openai, $0) }
    let (provider, path) = try #require(target)

    let samples = try Data(contentsOf: URL(fileURLWithPath: path))
    let maxBytes = Int(provider.sampleRate) * 2 * 8
    guard !samples.isEmpty, samples.count <= maxBytes, samples.count.isMultiple(of: 2) else {
      throw MurmurError("测试音频必须为 8 秒以内的 PCM16 单声道原始数据")
    }

    let store = ConfigStore(createTemplateIfMissing: false)
    let key = store.apiKey(for: provider)
    guard !key.isEmpty else {
      throw MurmurError("未在 ~/.config/murmur/config.json 配置 \(provider.displayName) Key")
    }

    let suite = UUID().uuidString
    let defaults = try #require(UserDefaults(suiteName: suite))
    let board = NSPasteboard.withUniqueName()
    defer {
      defaults.removePersistentDomain(forName: suite)
      board.releaseGlobally()
    }

    let engine = DictationEngine(
      configStore: store, defaults: defaults, clipboard: ClipboardVault(board: board))
    defer { engine.cancel() }

    let client = TranscriberFactory.make(
      provider: provider,
      model: store.model(for: provider),
      endpoint: store.endpoint(for: provider)
    )
    engine.phase = .listening
    engine.attach(client)
    let task = Task { await client.run(key: key) }

    for _ in 0..<200 where !client.ready && !client.closed {
      try await Task.sleep(for: .milliseconds(50))
    }
    guard client.ready else { throw MurmurError("\(provider.displayName) 握手失败") }

    let frameBytes = Int(provider.sampleRate) * 2 / 20
    for offset in stride(from: 0, to: samples.count, by: frameBytes) {
      let frame = samples.subdata(in: offset..<min(offset + frameBytes, samples.count))
      client.appendAudio(frame)
      engine.lastVoice = Date()
      try await Task.sleep(for: .milliseconds(50))
    }
    engine.finish()

    for _ in 0..<80 where engine.phase == .finalizing {
      try await Task.sleep(for: .milliseconds(50))
    }

    let text: String
    if engine.phase == .awaitingCopy {
      #expect(!engine.pendingCopyText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
      engine.confirmPendingCopy()
      text = try #require(board.string(forType: .string))
    } else {
      text = try #require(board.string(forType: .string))
    }
    #expect(!text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
    client.close()
    await task.value
  }
}
