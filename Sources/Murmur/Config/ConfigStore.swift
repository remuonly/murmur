import Darwin
import Foundation

struct ProviderSettings: Codable, Equatable, Sendable {
  var apiKey: String
  var model: String
  var baseURL: String

  enum CodingKeys: String, CodingKey {
    case apiKey = "api_key"
    case model
    case baseURL = "base_url"
  }

  init(apiKey: String = "", model: String = "", baseURL: String = "") {
    self.apiKey = apiKey
    self.model = model
    self.baseURL = baseURL
  }

  init(from decoder: Decoder) throws {
    let container = try decoder.container(keyedBy: CodingKeys.self)
    apiKey = try container.decodeIfPresent(String.self, forKey: .apiKey) ?? ""
    model = try container.decodeIfPresent(String.self, forKey: .model) ?? ""
    baseURL = try container.decodeIfPresent(String.self, forKey: .baseURL) ?? ""
  }
}

struct AudioSettings: Codable, Equatable, Sendable {
  var inputDevice: String
  var soundEffects: Bool

  enum CodingKeys: String, CodingKey {
    case inputDevice = "input_device"
    case soundEffects = "sound_effects"
  }

  init(inputDevice: String = "default", soundEffects: Bool = true) {
    self.inputDevice = inputDevice
    self.soundEffects = soundEffects
  }

  init(from decoder: Decoder) throws {
    let container = try decoder.container(keyedBy: CodingKeys.self)
    inputDevice = try container.decodeIfPresent(String.self, forKey: .inputDevice) ?? "default"
    soundEffects = try container.decodeIfPresent(Bool.self, forKey: .soundEffects) ?? true
  }
}

struct MurmurConfig: Codable, Equatable, Sendable {
  var provider: TranscriberProvider
  var gemini: ProviderSettings
  var openai: ProviderSettings
  var audio: AudioSettings
  var launchAtLogin: Bool
  var checkUpdates: Bool
  var prewarm: Bool

  enum CodingKeys: String, CodingKey {
    case provider
    case gemini
    case openai
    case audio
    case launchAtLogin = "launch_at_login"
    case checkUpdates = "check_updates"
    case prewarm
  }

  static let defaultTemplate = MurmurConfig(
    provider: .gemini,
    gemini: ProviderSettings(
      apiKey: "$GEMINI_API_KEY",
      model: TranscriberProvider.gemini.defaultModel,
      baseURL: ""
    ),
    openai: ProviderSettings(
      apiKey: "$OPENAI_API_KEY",
      model: TranscriberProvider.openai.defaultModel,
      baseURL: ""
    ),
    audio: AudioSettings(inputDevice: "default", soundEffects: true),
    launchAtLogin: false,
    checkUpdates: true,
    prewarm: false
  )

  init(
    provider: TranscriberProvider = .gemini,
    gemini: ProviderSettings = ProviderSettings(
      apiKey: "$GEMINI_API_KEY", model: TranscriberProvider.gemini.defaultModel, baseURL: ""),
    openai: ProviderSettings = ProviderSettings(
      apiKey: "$OPENAI_API_KEY", model: TranscriberProvider.openai.defaultModel, baseURL: ""),
    audio: AudioSettings = AudioSettings(),
    launchAtLogin: Bool = false,
    checkUpdates: Bool = true,
    prewarm: Bool = false
  ) {
    self.provider = provider
    self.gemini = gemini
    self.openai = openai
    self.audio = audio
    self.launchAtLogin = launchAtLogin
    self.checkUpdates = checkUpdates
    self.prewarm = prewarm
  }

  init(from decoder: Decoder) throws {
    let container = try decoder.container(keyedBy: CodingKeys.self)
    provider = try container.decodeIfPresent(TranscriberProvider.self, forKey: .provider) ?? .gemini
    gemini = try container.decodeIfPresent(ProviderSettings.self, forKey: .gemini)
      ?? Self.defaultTemplate.gemini
    openai = try container.decodeIfPresent(ProviderSettings.self, forKey: .openai)
      ?? Self.defaultTemplate.openai
    audio = try container.decodeIfPresent(AudioSettings.self, forKey: .audio) ?? AudioSettings()
    launchAtLogin = try container.decodeIfPresent(Bool.self, forKey: .launchAtLogin) ?? false
    checkUpdates = try container.decodeIfPresent(Bool.self, forKey: .checkUpdates) ?? true
    prewarm = try container.decodeIfPresent(Bool.self, forKey: .prewarm) ?? false
  }

  func settings(for target: TranscriberProvider) -> ProviderSettings {
    switch target {
    case .gemini: gemini
    case .openai: openai
    }
  }

  func resolvedModel(for target: TranscriberProvider) -> String {
    let trimmed = settings(for: target).model.trimmingCharacters(in: .whitespacesAndNewlines)
    return trimmed.isEmpty ? target.defaultModel : trimmed
  }

  func resolvedAPIKey(
    for target: TranscriberProvider,
    environment: [String: String] = ProcessInfo.processInfo.environment
  ) -> String {
    let raw = settings(for: target).apiKey.trimmingCharacters(in: .whitespacesAndNewlines)
    guard !raw.isEmpty else { return "" }
    if raw.hasPrefix("${") && raw.hasSuffix("}") && raw.count > 3 {
      let name = String(raw.dropFirst(2).dropLast())
      return environment[name]?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
    }
    if raw.hasPrefix("$") && raw.count > 1 {
      let name = String(raw.dropFirst())
      return environment[name]?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
    }
    return raw
  }

  func resolvedEndpoint(for target: TranscriberProvider) -> URL {
    let custom = settings(for: target).baseURL.trimmingCharacters(in: .whitespacesAndNewlines)
    return EndpointResolver.resolve(customBaseURL: custom, for: target)
  }

  func validateCustomEndpoints() -> String? {
    for target in [TranscriberProvider.gemini, TranscriberProvider.openai] {
      let custom = settings(for: target).baseURL.trimmingCharacters(in: .whitespacesAndNewlines)
      guard !custom.isEmpty else { continue }
      if case .failure(let error) = EndpointResolver.resolveValidated(
        customBaseURL: custom, for: target)
      {
        return error.errorDescription ?? "\(target.displayName) base_url 无效"
      }
    }
    return nil
  }

  var resolvedInputDeviceQuery: String? {
    let trimmed = audio.inputDevice.trimmingCharacters(in: .whitespacesAndNewlines)
    if trimmed.isEmpty || trimmed.caseInsensitiveCompare("default") == .orderedSame {
      return nil
    }
    return trimmed
  }
}

enum EndpointResolver {
  /// Validates and normalizes `customBaseURL`:
  /// - Empty string resolves to the official provider endpoint.
  /// - Non-empty remote URLs require `https://` or `wss://`, a valid host, and no userinfo/fragment.
  /// - Plaintext `http://` / `ws://` is permitted ONLY for explicit local loopback hosts
  ///   (`localhost`, `127.0.0.1`, `::1`, `[::1]`) for local development/testing.
  /// - Invalid non-empty URLs return `.failure` rather than silently sending custom credentials to
  ///   the official provider endpoint.
  static func resolveValidated(customBaseURL: String, for provider: TranscriberProvider)
    -> Result<URL, MurmurError>
  {
    let defaultURL = defaultEndpoint(for: provider)
    let raw = customBaseURL.trimmingCharacters(in: .whitespacesAndNewlines)
    if raw.isEmpty {
      return .success(defaultURL)
    }

    guard var components = URLComponents(string: raw),
      let scheme = components.scheme?.lowercased(),
      let host = components.host?.lowercased(),
      !host.isEmpty
    else {
      return .failure(MurmurError("\(provider.displayName) 的 base_url 格式无效"))
    }

    guard components.user == nil, components.password == nil else {
      return .failure(MurmurError("\(provider.displayName) 的 base_url 不能包含用户名或密码"))
    }
    components.fragment = nil

    let isLoopback = isLoopbackHost(host)
    switch scheme {
    case "https":
      components.scheme = "wss"
    case "wss":
      components.scheme = "wss"
    case "http":
      guard isLoopback else {
        return .failure(MurmurError("\(provider.displayName) 的远程 base_url 必须使用 https:// 或 wss://"))
      }
      components.scheme = "ws"
    case "ws":
      guard isLoopback else {
        return .failure(MurmurError("\(provider.displayName) 的远程 base_url 必须使用 https:// 或 wss://"))
      }
      components.scheme = "ws"
    default:
      return .failure(MurmurError("\(provider.displayName) 的 base_url 协议不受支持"))
    }

    switch provider {
    case .gemini:
      let path = components.path
      if path.isEmpty || path == "/" {
        components.path =
          "/ws/google.ai.generativelanguage.v1beta.GenerativeService.BidiGenerateContent"
      } else if !path.contains("BidiGenerateContent") && !path.contains("/ws/") {
        let trimmed = path.hasSuffix("/") ? String(path.dropLast()) : path
        components.path =
          trimmed + "/ws/google.ai.generativelanguage.v1beta.GenerativeService.BidiGenerateContent"
      }
      guard let url = components.url else {
        return .failure(MurmurError("\(provider.displayName) 的 base_url 格式无效"))
      }
      return .success(url)

    case .openai:
      let path = components.path
      if path.isEmpty || path == "/" {
        components.path = "/v1/realtime"
      } else if !path.contains("realtime") {
        let trimmed = path.hasSuffix("/") ? String(path.dropLast()) : path
        if trimmed.hasSuffix("/v1") {
          components.path = trimmed + "/realtime"
        } else {
          components.path = trimmed + "/v1/realtime"
        }
      }
      var queryItems = components.queryItems ?? []
      if !queryItems.contains(where: { $0.name == "intent" }) {
        queryItems.append(URLQueryItem(name: "intent", value: "transcription"))
        components.queryItems = queryItems
      }
      guard let url = components.url else {
        return .failure(MurmurError("\(provider.displayName) 的 base_url 格式无效"))
      }
      return .success(url)
    }
  }

  static func resolve(customBaseURL: String, for provider: TranscriberProvider) -> URL {
    switch resolveValidated(customBaseURL: customBaseURL, for: provider) {
    case .success(let url):
      return url
    case .failure:
      return defaultEndpoint(for: provider)
    }
  }

  private static func isLoopbackHost(_ host: String) -> Bool {
    switch host {
    case "localhost", "127.0.0.1", "::1", "[::1]":
      return true
    default:
      return false
    }
  }

  static func defaultEndpoint(for provider: TranscriberProvider) -> URL {
    switch provider {
    case .gemini:
      URL(string: GeminiTranscriber.defaultEndpoint)!
    case .openai:
      URL(string: OpenAITranscriber.defaultEndpoint)!
    }
  }
}

struct SessionConfigSnapshot: Equatable, Sendable {
  let provider: TranscriberProvider
  let model: String
  let endpoint: URL
  let apiKey: String
  let credentialGeneration: UInt64
  let prewarmEnabled: Bool

  var prewarmKey: PrewarmKey {
    PrewarmKey(
      provider: provider,
      model: model,
      endpointString: endpoint.absoluteString,
      credentialGeneration: credentialGeneration
    )
  }

  var isDedicatedTranscribeModel: Bool {
    switch provider {
    case .gemini:
      model.localizedCaseInsensitiveContains("transcribe")
    case .openai:
      true
    }
  }
}

struct PrewarmKey: Equatable, Hashable, Sendable {
  let provider: TranscriberProvider
  let model: String
  let endpointString: String
  let credentialGeneration: UInt64
}

@MainActor
final class ConfigStore {
  static var defaultConfigURL: URL {
    if let override = ProcessInfo.processInfo.environment["MURMUR_CONFIG_PATH"]?
      .trimmingCharacters(in: .whitespacesAndNewlines),
      !override.isEmpty
    {
      return URL(fileURLWithPath: (override as NSString).expandingTildeInPath)
    }
    return FileManager.default.homeDirectoryForCurrentUser
      .appendingPathComponent(".config/murmur/config.json")
  }

  private struct FileFingerprint: Equatable {
    let exists: Bool
    let inode: UInt64
    let mtimeSec: Int
    let mtimeNsec: Int
    let size: Int64

    static func capture(at url: URL) -> FileFingerprint {
      let resolvedPath = url.resolvingSymlinksInPath().path
      var st = stat()
      guard stat(resolvedPath, &st) == 0 else {
        return FileFingerprint(exists: false, inode: 0, mtimeSec: 0, mtimeNsec: 0, size: 0)
      }
      return FileFingerprint(
        exists: true,
        inode: UInt64(st.st_ino),
        mtimeSec: st.st_mtimespec.tv_sec,
        mtimeNsec: st.st_mtimespec.tv_nsec,
        size: Int64(st.st_size)
      )
    }
  }

  let fileURL: URL
  let environment: [String: String]
  private(set) var config: MurmurConfig
  private(set) var lastError: String?
  /// Increments ONLY when resolved provider connection settings (provider, model, endpoint, or API key)
  /// change — edits to unrelated keys like `sound_effects` or `check_updates` keep this stable.
  private(set) var credentialGeneration: UInt64 = 1

  var onReload: (() -> Void)?
  var onConnectionConfigChanged: (() -> Void)?

  private var directoryFD: Int32 = -1
  private var directorySource: DispatchSourceFileSystemObject?
  private var fileFD: Int32 = -1
  private var fileSource: DispatchSourceFileSystemObject?
  private var watchedFileInode: UInt64 = 0
  private var lastFingerprint: FileFingerprint?
  private var reloadDebounce: DispatchWorkItem?
  private var pollTimer: Timer?
  private var watching = false

  init(
    fileURL: URL = ConfigStore.defaultConfigURL,
    environment: [String: String] = ProcessInfo.processInfo.environment,
    createTemplateIfMissing: Bool = false
  ) {
    self.fileURL = fileURL
    self.environment = environment
    self.config = .defaultTemplate
    if createTemplateIfMissing {
      ensureTemplateExists()
    }
    reload(notify: false)
  }

  var activeProvider: TranscriberProvider { config.provider }
  var activeModel: String { config.resolvedModel(for: config.provider) }
  var activeAPIKey: String { config.resolvedAPIKey(for: config.provider, environment: environment) }
  var activeEndpoint: URL { config.resolvedEndpoint(for: config.provider) }
  var hasActiveAPIKey: Bool { !activeAPIKey.isEmpty }
  var soundEnabled: Bool { config.audio.soundEffects }
  var inputDeviceQuery: String? { config.resolvedInputDeviceQuery }
  var launchAtLogin: Bool { config.launchAtLogin }
  var checkUpdatesEnabled: Bool { config.checkUpdates }
  var prewarmEnabled: Bool { config.prewarm }

  func sessionSnapshot(for target: TranscriberProvider? = nil) -> SessionConfigSnapshot {
    let resolvedProvider = target ?? config.provider
    return SessionConfigSnapshot(
      provider: resolvedProvider,
      model: config.resolvedModel(for: resolvedProvider),
      endpoint: config.resolvedEndpoint(for: resolvedProvider),
      apiKey: config.resolvedAPIKey(for: resolvedProvider, environment: environment),
      credentialGeneration: credentialGeneration,
      prewarmEnabled: config.prewarm
    )
  }

  func model(for target: TranscriberProvider) -> String {
    config.resolvedModel(for: target)
  }

  func apiKey(for target: TranscriberProvider) -> String {
    config.resolvedAPIKey(for: target, environment: environment)
  }

  func endpoint(for target: TranscriberProvider) -> URL {
    config.resolvedEndpoint(for: target)
  }

  @discardableResult
  func ensureTemplateExists() -> Bool {
    let fm = FileManager.default
    let dir = fileURL.deletingLastPathComponent()
    do {
      try fm.createDirectory(at: dir, withIntermediateDirectories: true)
      try? fm.setAttributes([.posixPermissions: 0o700], ofItemAtPath: dir.path)
      guard !fm.fileExists(atPath: fileURL.path) else { return false }

      let encoder = JSONEncoder()
      encoder.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
      let data = try encoder.encode(MurmurConfig.defaultTemplate)
      try data.write(to: fileURL, options: .atomic)
      try? fm.setAttributes([.posixPermissions: 0o600], ofItemAtPath: fileURL.path)
      MurmurLog.info("config_template_created")
      return true
    } catch {
      lastError = "无法创建配置文件：\(error.localizedDescription)"
      MurmurLog.error("config_template_create_failed")
      return false
    }
  }

  /// Lightweight stat() check that reloads immediately only when inode, mtime, or size changed.
  @discardableResult
  func reloadIfChanged(notify: Bool = true) -> Bool {
    let current = FileFingerprint.capture(at: fileURL)
    guard current != lastFingerprint else { return false }
    if watching && current.inode != watchedFileInode {
      attachFileWatcher()
    }
    return reload(notify: notify)
  }

  private struct ConnectionFingerprint: Equatable {
    let provider: TranscriberProvider
    let geminiModel: String
    let geminiEndpoint: String
    let geminiKey: String
    let openaiModel: String
    let openaiEndpoint: String
    let openaiKey: String

    init(config: MurmurConfig, environment: [String: String]) {
      provider = config.provider
      geminiModel = config.resolvedModel(for: .gemini)
      geminiEndpoint = config.resolvedEndpoint(for: .gemini).absoluteString
      geminiKey = config.resolvedAPIKey(for: .gemini, environment: environment)
      openaiModel = config.resolvedModel(for: .openai)
      openaiEndpoint = config.resolvedEndpoint(for: .openai).absoluteString
      openaiKey = config.resolvedAPIKey(for: .openai, environment: environment)
    }
  }

  @discardableResult
  func reload(notify: Bool = true) -> Bool {
    lastFingerprint = FileFingerprint.capture(at: fileURL)
    let fm = FileManager.default
    let previousConnectionKey = ConnectionFingerprint(config: config, environment: environment)
    let previousPrewarmEnabled = config.prewarm

    guard fm.fileExists(atPath: fileURL.path) else {
      let hadError = lastError != nil
      let changed = (config != .defaultTemplate) || hadError
      lastError = nil
      config = .defaultTemplate
      let nextConnectionKey = ConnectionFingerprint(config: config, environment: environment)
      let connectionChanged = previousConnectionKey != nextConnectionKey
      if connectionChanged {
        credentialGeneration &+= 1
      }
      if (connectionChanged || previousPrewarmEnabled != config.prewarm) && notify {
        onConnectionConfigChanged?()
      }
      if changed && notify { onReload?() }
      return true
    }

    do {
      let data = try Data(contentsOf: fileURL)
      let decoded = try JSONDecoder().decode(MurmurConfig.self, from: data)
      if let endpointErr = decoded.validateCustomEndpoints() {
        let changed = lastError != endpointErr
        lastError = endpointErr
        MurmurLog.error("config_endpoint_invalid")
        if changed && notify { onReload?() }
        return false
      }
      let changed = (decoded != config) || (lastError != nil)
      config = decoded
      lastError = nil
      let nextConnectionKey = ConnectionFingerprint(config: config, environment: environment)
      let connectionChanged = previousConnectionKey != nextConnectionKey
      let prewarmPolicyChanged = previousPrewarmEnabled != config.prewarm
      if connectionChanged {
        credentialGeneration &+= 1
      }
      if changed {
        MurmurLog.info("config_reloaded provider=\(config.provider.rawValue)")
        if (connectionChanged || prewarmPolicyChanged) && notify {
          onConnectionConfigChanged?()
        }
        if notify { onReload?() }
      }
      return true
    } catch {
      let summary = Self.readableDecodeError(error)
      let changed = lastError != summary
      lastError = summary
      MurmurLog.error("config_parse_error")
      if changed && notify { onReload?() }
      return false
    }
  }

  /// Watches BOTH `~/.config/murmur/` (atomic rename saves from vim/VS Code/Zed) AND `config.json`
  /// directly (in-place overwrites from echo/nano/TextEdit), plus a 1.5s stat() safety net for
  /// cross-directory symlinks — making hot-reload 100% automatic with zero manual button needed.
  func startWatching() {
    stopWatching()
    watching = true
    let dir = fileURL.deletingLastPathComponent()
    try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)

    let fd = open(dir.path, O_EVTONLY)
    if fd >= 0 {
      directoryFD = fd
      let source = DispatchSource.makeFileSystemObjectSource(
        fileDescriptor: fd,
        eventMask: [.write, .rename, .delete, .attrib, .extend, .link, .revoke],
        queue: .main
      )
      source.setEventHandler { [weak self] in
        MainActor.assumeIsolated {
          self?.scheduleDebouncedReload(reattachFileWatcher: true)
        }
      }
      source.setCancelHandler {
        close(fd)
      }
      directorySource = source
      source.resume()
    }

    attachFileWatcher()

    let timer = Timer(timeInterval: 3.0, repeats: true) { [weak self] _ in
      MainActor.assumeIsolated {
        _ = self?.reloadIfChanged(notify: true)
      }
    }
    timer.tolerance = 0.5
    pollTimer = timer
    RunLoop.main.add(timer, forMode: .common)
  }

  private func attachFileWatcher() {
    detachFileWatcher()
    let resolved = fileURL.resolvingSymlinksInPath()
    let fd = open(resolved.path, O_EVTONLY)
    guard fd >= 0 else {
      watchedFileInode = 0
      return
    }
    var st = stat()
    watchedFileInode = fstat(fd, &st) == 0 ? UInt64(st.st_ino) : 0
    fileFD = fd

    let source = DispatchSource.makeFileSystemObjectSource(
      fileDescriptor: fd,
      eventMask: [.write, .extend, .attrib, .rename, .delete, .revoke],
      queue: .main
    )
    source.setEventHandler { [weak self] in
      let flags = source.data
      let replaced = flags.contains(.delete) || flags.contains(.rename) || flags.contains(.revoke)
      MainActor.assumeIsolated {
        self?.scheduleDebouncedReload(reattachFileWatcher: replaced)
      }
    }
    source.setCancelHandler {
      close(fd)
    }
    fileSource = source
    source.resume()
  }

  private func detachFileWatcher() {
    watchedFileInode = 0
    if let source = fileSource {
      fileSource = nil
      fileFD = -1
      source.cancel()
    } else if fileFD >= 0 {
      close(fileFD)
      fileFD = -1
    }
  }

  func stopWatching() {
    watching = false
    reloadDebounce?.cancel()
    reloadDebounce = nil
    pollTimer?.invalidate()
    pollTimer = nil
    detachFileWatcher()
    if let source = directorySource {
      directorySource = nil
      directoryFD = -1
      source.cancel()
    } else if directoryFD >= 0 {
      close(directoryFD)
      directoryFD = -1
    }
  }

  private func scheduleDebouncedReload(reattachFileWatcher: Bool) {
    reloadDebounce?.cancel()
    let work = DispatchWorkItem { [weak self] in
      Task { @MainActor [weak self] in
        guard let self else { return }
        if reattachFileWatcher && self.watching {
          self.attachFileWatcher()
        }
        self.reload(notify: true)
      }
    }
    reloadDebounce = work
    DispatchQueue.main.asyncAfter(deadline: .now() + 0.10, execute: work)
  }

  private static func readableDecodeError(_ error: Error) -> String {
    if let decoding = error as? DecodingError {
      switch decoding {
      case .dataCorrupted(let ctx):
        return ctx.debugDescription
      case .typeMismatch(_, let ctx):
        let path = ctx.codingPath.map(\.stringValue).joined(separator: ".")
        return path.isEmpty ? "字段类型错误" : "\(path) 字段类型错误"
      case .valueNotFound(_, let ctx):
        let path = ctx.codingPath.map(\.stringValue).joined(separator: ".")
        return path.isEmpty ? "缺少必要字段" : "\(path) 不能为空"
      case .keyNotFound(let key, _):
        return "缺少字段 \(key.stringValue)"
      @unknown default:
        return decoding.localizedDescription
      }
    }
    return error.localizedDescription
  }
}
