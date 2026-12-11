import AppKit
import CryptoKit
import Foundation

struct AppVersion: Comparable, Equatable, Hashable, Sendable, CustomStringConvertible {
  let major: Int
  let minor: Int
  let patch: Int

  var description: String { "\(major).\(minor).\(patch)" }

  init(major: Int, minor: Int, patch: Int) {
    self.major = max(0, major)
    self.minor = max(0, minor)
    self.patch = max(0, patch)
  }

  init?(string: String) {
    let trimmed = string.trimmingCharacters(in: .whitespacesAndNewlines)
    let stripped =
      trimmed.hasPrefix("v") || trimmed.hasPrefix("V") ? String(trimmed.dropFirst()) : trimmed
    let core = stripped.split(separator: "-", maxSplits: 1).first.map(String.init) ?? stripped
    let parts = core.split(separator: ".").map(String.init)
    guard !parts.isEmpty, parts.count <= 3 else { return nil }
    guard let maj = Int(parts[0]) else { return nil }
    let minVal = parts.count > 1 ? Int(parts[1]) : 0
    let patVal = parts.count > 2 ? Int(parts[2]) : 0
    guard let minVal, let patVal else { return nil }
    self.init(major: maj, minor: minVal, patch: patVal)
  }

  static func < (lhs: AppVersion, rhs: AppVersion) -> Bool {
    if lhs.major != rhs.major { return lhs.major < rhs.major }
    if lhs.minor != rhs.minor { return lhs.minor < rhs.minor }
    return lhs.patch < rhs.patch
  }

  static var current: AppVersion {
    if let raw = Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String,
      let parsed = AppVersion(string: raw)
    {
      return parsed
    }
    return AppVersion(major: 0, minor: 1, patch: 15)
  }

  static var buildNumber: String {
    (Bundle.main.object(forInfoDictionaryKey: "CFBundleVersion") as? String) ?? "dev"
  }

  static var displayTag: String {
    "v\(current)"
  }
}

struct ReleaseInfo: Equatable, Sendable {
  let version: AppVersion
  let tagName: String
  let downloadURL: URL
  let sha256URL: URL?
  let releaseNotesURL: URL
  let notes: String
}

enum UpdateState: Equatable, Sendable {
  case idle
  case checking
  case upToDate(AppVersion)
  case available(ReleaseInfo)
  case installing(AppVersion)
  case failed(String)
}

@MainActor
final class AppUpdater {
  typealias DataFetcher = @Sendable (URLRequest) async throws -> (Data, URLResponse)

  nonisolated static let defaultRepo = "remuonly/murmur"

  private(set) var state: UpdateState = .idle {
    didSet {
      if oldValue != state { onStateChange?() }
    }
  }

  var onStateChange: (() -> Void)?

  private let repo: String
  private let currentVersion: AppVersion
  private let fetchData: DataFetcher
  private var periodicTimer: Timer?
  private var initialCheckWork: DispatchWorkItem?
  private var activeTask: Task<Void, Never>?

  init(
    repo: String = AppUpdater.configuredRepo,
    currentVersion: AppVersion = .current,
    fetchData: @escaping DataFetcher = { request in
      try await URLSession.shared.data(for: request)
    }
  ) {
    self.repo = repo
    self.currentVersion = currentVersion
    self.fetchData = fetchData
  }

  static var configuredRepo: String {
    if let env = ProcessInfo.processInfo.environment["MURMUR_UPDATE_REPO"]?
      .trimmingCharacters(in: .whitespacesAndNewlines),
      !env.isEmpty
    {
      return env
    }
    if let plist = Bundle.main.object(forInfoDictionaryKey: "MurmurUpdateRepo") as? String,
      !plist.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    {
      return plist.trimmingCharacters(in: .whitespacesAndNewlines)
    }
    return defaultRepo
  }

  var availableRelease: ReleaseInfo? {
    if case .available(let info) = state { return info }
    return nil
  }

  var menuTitle: String {
    switch state {
    case .checking:
      return "正在检查更新…"
    case .installing(let version):
      return "正在安装 v\(version)…"
    case .available(let release):
      return "更新到 v\(release.version)…"
    case .upToDate:
      return "检查更新（v\(currentVersion) 已最新）"
    case .idle, .failed:
      return "检查更新（v\(currentVersion)）"
    }
  }

  var isBusy: Bool {
    switch state {
    case .checking, .installing: true
    default: false
    }
  }

  func startBackgroundChecks(isEnabled: @escaping @MainActor () -> Bool) {
    stopBackgroundChecks()
    guard Bundle.main.bundleURL.pathExtension == "app" else { return }

    let initial = DispatchWorkItem { [weak self] in
      Task { @MainActor [weak self] in
        guard let self, isEnabled() else { return }
        self.checkForUpdates(userInitiated: false)
      }
    }
    initialCheckWork = initial
    DispatchQueue.main.asyncAfter(deadline: .now() + 12.0, execute: initial)

    let timer = Timer(timeInterval: 86_400, repeats: true) { [weak self] _ in
      Task { @MainActor [weak self] in
        guard let self, isEnabled() else { return }
        self.checkForUpdates(userInitiated: false)
      }
    }
    periodicTimer = timer
    RunLoop.main.add(timer, forMode: .common)
  }

  func stopBackgroundChecks() {
    initialCheckWork?.cancel()
    initialCheckWork = nil
    periodicTimer?.invalidate()
    periodicTimer = nil
    activeTask?.cancel()
    activeTask = nil
  }

  private enum ReleaseLookupOutcome {
    case available(ReleaseInfo)
    case upToDate
    case noPublicRelease
  }

  func checkForUpdates(userInitiated: Bool) {
    guard !isBusy else { return }
    state = .checking

    let repoSlug = repo
    let current = currentVersion
    let fetcher = fetchData

    activeTask = Task { [weak self] in
      guard let self else { return }
      do {
        let outcome = try await Self.lookupLatestRelease(
          repoSlug: repoSlug,
          currentVersion: current,
          fetcher: fetcher
        )
        switch outcome {
        case .available(let release):
          self.state = .available(release)
          MurmurLog.info("Update available: v\(release.version)")
          if userInitiated {
            self.promptInstall(release)
          }
        case .upToDate:
          self.state = .upToDate(current)
          if userInitiated {
            self.presentInfoAlert(
              title: "当前已是最新版本",
              message: "Murmur v\(current) 已是最新版本。"
            )
          }
        case .noPublicRelease:
          self.state = .upToDate(current)
          if userInitiated {
            self.presentInfoAlert(
              title: "尚未发布线上版本",
              message:
                "当前运行 Murmur v\(current)（\(repoSlug) 暂未发布 Release）。\n\n本地升级请运行 ./script/build_and_run.sh --install。"
            )
          }
        }
      } catch {
        let message = error.localizedDescription
        MurmurLog.error("update_check_failed")
        self.state = userInitiated ? .failed(message) : .idle
        if userInitiated {
          self.presentInfoAlert(title: "检查更新失败", message: message)
        }
      }
    }
  }

  /// Queries GitHub's public `github.com/<repo>/releases/latest` endpoint (exempt from `api.github.com`'s
  /// 60 req/hr shared-IP rate limit), then enriches release notes via the public REST API when available.
  private nonisolated static func lookupLatestRelease(
    repoSlug: String,
    currentVersion: AppVersion,
    fetcher: DataFetcher
  ) async throws -> ReleaseLookupOutcome {
    guard let webURL = URL(string: "https://github.com/\(repoSlug)/releases/latest") else {
      throw MurmurError("更新仓库地址无效")
    }
    var webReq = URLRequest(url: webURL, timeoutInterval: 15)
    webReq.setValue("application/json", forHTTPHeaderField: "Accept")
    webReq.setValue("Murmur/\(currentVersion)", forHTTPHeaderField: "User-Agent")

    let (webData, webResp) = try await fetcher(webReq)
    if let http = webResp as? HTTPURLResponse {
      if http.statusCode == 404 {
        return .noPublicRelease
      }
      guard (200...299).contains(http.statusCode) else {
        throw MurmurError(describeHTTPError(http, body: webData))
      }
    }

    guard let tagName = parseWebLatestReleaseTag(data: webData, finalURL: webResp.url),
      let remoteVersion = AppVersion(string: tagName)
    else {
      return .noPublicRelease
    }
    guard remoteVersion > currentVersion else {
      return .upToDate
    }

    // Best-effort enrichment via public REST API for release notes & custom asset filenames;
    // falls back cleanly to standard public release download URLs if shared-IP rate-limited.
    if let encodedTag = tagName.addingPercentEncoding(withAllowedCharacters: .urlPathAllowed),
      let tagAPIURL = URL(
        string: "https://api.github.com/repos/\(repoSlug)/releases/tags/\(encodedTag)")
    {
      var apiReq = URLRequest(url: tagAPIURL, timeoutInterval: 10)
      apiReq.setValue("application/vnd.github+json", forHTTPHeaderField: "Accept")
      apiReq.setValue("Murmur/\(currentVersion)", forHTTPHeaderField: "User-Agent")
      if let (apiData, apiResp) = try? await fetcher(apiReq),
        let http = apiResp as? HTTPURLResponse,
        (200...299).contains(http.statusCode),
        let enriched = try? parseLatestRelease(data: apiData, currentVersion: currentVersion)
      {
        return .available(enriched)
      }
    }

    guard
      let fallback = makeWebFallbackRelease(
        repoSlug: repoSlug, tagName: tagName, version: remoteVersion)
    else {
      throw MurmurError("无法构造 v\(remoteVersion) 下载地址")
    }
    return .available(fallback)
  }

  nonisolated static func describeHTTPError(_ http: HTTPURLResponse, body: Data) -> String {
    let remaining = http.value(forHTTPHeaderField: "X-RateLimit-Remaining")
    let bodyText = String(data: body, encoding: .utf8) ?? ""
    if http.statusCode == 403 || http.statusCode == 429 {
      if remaining == "0" || bodyText.localizedCaseInsensitiveContains("rate limit") {
        return "GitHub 访问暂时触发频率限制，请稍后再试。"
      }
      return "GitHub 拒绝访问（HTTP \(http.statusCode)），请检查网络连接或代理设置。"
    }
    return "GitHub 返回 HTTP \(http.statusCode)"
  }

  func promptInstall(_ release: ReleaseInfo) {
    NSApp.activate(ignoringOtherApps: true)
    let alert = NSAlert()
    alert.alertStyle = .informational
    alert.messageText = "发现新版本 Murmur v\(release.version)"
    let summary =
      release.notes.isEmpty
      ? "将原地原子替换当前应用并自动重启，保留辅助功能与麦克风权限。"
      : String(release.notes.prefix(320))
    alert.informativeText = "当前版本 v\(currentVersion) → 新版本 v\(release.version)\n\n\(summary)"
    alert.addButton(withTitle: "立即更新并重启")
    alert.addButton(withTitle: "查看发布页")
    alert.addButton(withTitle: "稍后")

    switch alert.runModal() {
    case .alertFirstButtonReturn:
      installUpdate(release)
    case .alertSecondButtonReturn:
      NSWorkspace.shared.open(release.releaseNotesURL)
    default:
      break
    }
  }

  func installUpdate(_ release: ReleaseInfo) {
    guard !isBusy else { return }
    let currentBundleURL = Bundle.main.bundleURL
    guard currentBundleURL.pathExtension == "app" else {
      presentInfoAlert(
        title: "无法原地替换",
        message: "当前不是以 .app 应用包运行，请使用 ./script/build_and_run.sh --install 安装到 /Applications。"
      )
      return
    }

    let parentDir = currentBundleURL.deletingLastPathComponent()
    guard FileManager.default.isWritableFile(atPath: parentDir.path) else {
      presentInfoAlert(
        title: "目标目录不可写",
        message: "无法写入 \(parentDir.path)，请将 Murmur.app 移至 /Applications 或手动更新。"
      )
      return
    }

    state = .installing(release.version)
    let current = currentVersion
    let fetcher = fetchData

    activeTask = Task { [weak self] in
      guard let self else { return }
      let stagingRoot = FileManager.default.temporaryDirectory
        .appendingPathComponent("murmur-update-\(UUID().uuidString)", isDirectory: true)
      do {
        try FileManager.default.createDirectory(at: stagingRoot, withIntermediateDirectories: true)

        // 1. Validate trusted HTTPS GitHub origin & download release archive
        guard Self.isTrustedDownloadURL(release.downloadURL) else {
          throw MurmurError("更新包下载地址不受信任，已中止安装")
        }
        var zipReq = URLRequest(url: release.downloadURL, timeoutInterval: 120)
        zipReq.setValue("Murmur/\(current)", forHTTPHeaderField: "User-Agent")
        let (zipData, zipResp) = try await fetcher(zipReq)
        if let finalURL = zipResp.url, !Self.isTrustedDownloadURL(finalURL) {
          throw MurmurError("更新包重定向至不受信任的地址，已中止安装")
        }
        if let http = zipResp as? HTTPURLResponse, !(200...299).contains(http.statusCode) {
          throw MurmurError("下载更新包失败（\(Self.describeHTTPError(http, body: zipData))）")
        }
        guard zipData.count <= Self.maxArchiveBytes else {
          throw MurmurError("更新包体积异常，已中止安装")
        }

        // 2. Strictly verify SHA-256 checksum whenever published alongside the archive (fail-closed)
        if let shaURL = release.sha256URL {
          guard Self.isTrustedDownloadURL(shaURL) else {
            throw MurmurError("校验和下载地址不受信任，已中止安装")
          }
          var shaReq = URLRequest(url: shaURL, timeoutInterval: 20)
          shaReq.setValue("Murmur/\(current)", forHTTPHeaderField: "User-Agent")
          let (shaData, shaResp) = try await fetcher(shaReq)
          if let finalShaURL = shaResp.url, !Self.isTrustedDownloadURL(finalShaURL) {
            throw MurmurError("校验和地址重定向不受信任，已中止安装")
          }
          guard let http = shaResp as? HTTPURLResponse, (200...299).contains(http.statusCode),
            let text = String(data: shaData, encoding: .utf8),
            let expected = Self.parseSHA256Text(text)
          else {
            throw MurmurError("更新包 SHA-256 校验文件不可用或格式无效，已中止安装")
          }
          let actual = SHA256.hash(data: zipData).map { String(format: "%02x", $0) }.joined()
          guard actual.caseInsensitiveCompare(expected) == .orderedSame else {
            throw MurmurError("更新包 SHA-256 校验失败，已中止安装")
          }
        }

        let zipURL = stagingRoot.appendingPathComponent("Murmur-update.zip")
        try zipData.write(to: zipURL, options: .atomic)

        // 3. Extract & verify bundle integrity + signing identity continuity off main thread
        let extractDir = stagingRoot.appendingPathComponent("extracted", isDirectory: true)
        try FileManager.default.createDirectory(at: extractDir, withIntermediateDirectories: true)

        let stagedAppURL = try await Task.detached(priority: .userInitiated) {
          try Self.extractAndVerifyUpdate(
            zipURL: zipURL,
            extractDir: extractDir,
            currentAppURL: currentBundleURL
          )
        }.value

        // 4. Spawn detached atomic in-place swap & relaunch helper, then terminate cleanly
        try Self.launchAtomicSwapHelper(
          stagedAppURL: stagedAppURL,
          targetAppURL: currentBundleURL,
          cleanupRoot: stagingRoot,
          currentPID: ProcessInfo.processInfo.processIdentifier
        )
        MurmurLog.info("update_swap_launched version=\(release.version)")
        NSApp.terminate(nil)
      } catch {
        try? FileManager.default.removeItem(at: stagingRoot)
        let message = error.localizedDescription
        MurmurLog.error("update_install_failed")
        self.state = .available(release)
        self.presentInfoAlert(title: "安装更新失败", message: message)
      }
    }
  }

  private func presentInfoAlert(title: String, message: String) {
    NSApp.activate(ignoringOtherApps: true)
    let alert = NSAlert()
    alert.alertStyle = .informational
    alert.messageText = title
    alert.informativeText = message
    alert.addButton(withTitle: "好")
    alert.runModal()
  }

  // MARK: - Pure Testable Helpers
  nonisolated static func parseLatestRelease(
    data: Data,
    currentVersion: AppVersion
  ) throws -> ReleaseInfo? {
    guard let root = try JSONSerialization.jsonObject(with: data) as? [String: Any],
      let tagName = root["tag_name"] as? String,
      let remoteVersion = AppVersion(string: tagName)
    else {
      throw MurmurError("无法解析版本发布元数据")
    }
    guard remoteVersion > currentVersion else { return nil }

    let assets = (root["assets"] as? [[String: Any]]) ?? []
    let zipAsset = assets.first { item in
      guard let name = item["name"] as? String else { return false }
      let lower = name.lowercased()
      return lower.hasSuffix(".zip") && lower.contains("murmur")
    }
    guard let zipAsset,
      let zipName = zipAsset["name"] as? String,
      let downloadStr = zipAsset["browser_download_url"] as? String,
      let downloadURL = URL(string: downloadStr),
      isTrustedDownloadURL(downloadURL)
    else {
      throw MurmurError("v\(remoteVersion) 发布中未找到可信的 Murmur .zip 安装包")
    }

    let shaAsset = assets.first { item in
      guard let name = item["name"] as? String else { return false }
      return name.caseInsensitiveCompare("\(zipName).sha256") == .orderedSame
    }
    let shaURL = (shaAsset?["browser_download_url"] as? String)
      .flatMap(URL.init(string:))
      .flatMap { isTrustedDownloadURL($0) ? $0 : nil }
    let notesURL =
      (root["html_url"] as? String).flatMap(URL.init(string:))
      ?? URL(string: "https://github.com/\(defaultRepo)/releases")!
    let notes = (root["body"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""

    return ReleaseInfo(
      version: remoteVersion,
      tagName: tagName,
      downloadURL: downloadURL,
      sha256URL: shaURL,
      releaseNotesURL: notesURL,
      notes: notes
    )
  }

  /// Extracts the latest release tag from GitHub's rate-limit-free `github.com/<repo>/releases/latest`
  /// response (supports both `Accept: application/json` body and final redirect URL `/releases/tag/<tag>`).
  nonisolated static func parseWebLatestReleaseTag(data: Data, finalURL: URL?) -> String? {
    if !data.isEmpty,
      let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
      let tag = root["tag_name"] as? String,
      !tag.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    {
      return tag.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    if let path = finalURL?.path, let range = path.range(of: "/releases/tag/") {
      let tail = String(path[range.upperBound...]).trimmingCharacters(in: CharacterSet(charactersIn: "/"))
      let tag = tail.split(separator: "/").first.map(String.init) ?? ""
      if !tag.isEmpty {
        return tag.removingPercentEncoding ?? tag
      }
    }
    return nil
  }

  /// Constructs deterministic GitHub Release download URLs matching `build_and_run.sh --release`
  /// when `api.github.com` is rate-limited on shared exit IPs.
  nonisolated static func makeWebFallbackRelease(
    repoSlug: String,
    tagName: String,
    version: AppVersion
  ) -> ReleaseInfo? {
    let archiveName = "Murmur-v\(version).zip"
    guard let encodedTag = tagName.addingPercentEncoding(withAllowedCharacters: .urlPathAllowed),
      let downloadURL = URL(
        string: "https://github.com/\(repoSlug)/releases/download/\(encodedTag)/\(archiveName)"),
      let shaURL = URL(
        string:
          "https://github.com/\(repoSlug)/releases/download/\(encodedTag)/\(archiveName).sha256"),
      let notesURL = URL(string: "https://github.com/\(repoSlug)/releases/tag/\(encodedTag)")
    else {
      return nil
    }
    return ReleaseInfo(
      version: version,
      tagName: tagName,
      downloadURL: downloadURL,
      sha256URL: shaURL,
      releaseNotesURL: notesURL,
      notes: ""
    )
  }

  nonisolated static func parseSHA256Text(_ text: String) -> String? {
    let token = text.split(whereSeparator: { $0.isWhitespace }).first.map(String.init) ?? ""
    guard token.count == 64, token.allSatisfy({ $0.isHexDigit }) else { return nil }
    return token.lowercased()
  }

  nonisolated static func extractDesignatedClause(from rawOutput: String) -> String? {
    for line in rawOutput.split(whereSeparator: \.isNewline) {
      let trimmed = line.trimmingCharacters(in: .whitespacesAndNewlines)
      if let range = trimmed.range(of: "designated => ") {
        return String(trimmed[range.upperBound...]).trimmingCharacters(in: .whitespacesAndNewlines)
      }
    }
    return nil
  }

  nonisolated static let maxArchiveBytes = 128 * 1024 * 1024

  nonisolated static func isTrustedDownloadURL(_ url: URL) -> Bool {
    guard url.scheme?.lowercased() == "https",
      let host = url.host?.lowercased(),
      !host.isEmpty
    else { return false }
    if host == "github.com" || host == "objects.githubusercontent.com"
      || host == "release-assets.githubusercontent.com"
    {
      return true
    }
    return host.hasSuffix(".githubusercontent.com")
  }

  /// Ensures a certificate-signed installation will never be silently replaced by an unsigned or
  /// differently signed app (which would invalidate macOS TCC Accessibility & Microphone permissions).
  /// Fails closed if either the current or staged designated requirement cannot be read.
  nonisolated static func signingContinuityMatches(
    currentRequirement: String?, stagedRequirement: String?
  ) -> Bool {
    guard let staged = stagedRequirement, !staged.isEmpty else { return false }
    guard let current = currentRequirement, !current.isEmpty else { return false }
    // Ad-hoc builds pin to cdhash; allow upgrading from ad-hoc only to a non-ad-hoc signed build.
    if current.contains("cdhash ") { return !staged.contains("cdhash ") }
    return current == staged
  }

  private nonisolated static func extractAndVerifyUpdate(
    zipURL: URL,
    extractDir: URL,
    currentAppURL: URL
  ) throws -> URL {
    let unzip = try runProcess(
      "/usr/bin/ditto",
      arguments: ["-x", "-k", zipURL.path, extractDir.path]
    )
    guard unzip.status == 0 else {
      throw MurmurError("解压更新包失败：\(unzip.stderr)")
    }

    guard let stagedApp = findAppBundle(in: extractDir) else {
      throw MurmurError("更新包内未找到 Murmur.app")
    }

    let resolvedRoot = extractDir.resolvingSymlinksInPath().standardizedFileURL.path
    let resolvedApp = stagedApp.resolvingSymlinksInPath().standardizedFileURL.path
    guard resolvedApp.hasPrefix(resolvedRoot + "/") else {
      throw MurmurError("更新包解压路径异常，已中止安装")
    }

    let infoURL = stagedApp.appendingPathComponent("Contents/Info.plist")
    guard let plistData = try? Data(contentsOf: infoURL),
      let plist = try? PropertyListSerialization.propertyList(from: plistData, format: nil)
        as? [String: Any],
      (plist["CFBundleIdentifier"] as? String) == "app.murmur.dictation"
    else {
      throw MurmurError("更新包 Bundle Identifier 校验失败")
    }

    let verify = try runProcess(
      "/usr/bin/codesign",
      arguments: ["--verify", "--deep", "--strict", stagedApp.path]
    )
    guard verify.status == 0 else {
      throw MurmurError("更新包代码签名校验失败，已中止安装")
    }

    let currentDR = extractDesignatedClause(
      from: (try? runProcess("/usr/bin/codesign", arguments: ["-dr", "-", currentAppURL.path]))
        .map { $0.stdout + "\n" + $0.stderr } ?? ""
    )
    let stagedDR = extractDesignatedClause(
      from: (try? runProcess("/usr/bin/codesign", arguments: ["-dr", "-", stagedApp.path]))
        .map { $0.stdout + "\n" + $0.stderr } ?? ""
    )
    guard signingContinuityMatches(currentRequirement: currentDR, stagedRequirement: stagedDR)
    else {
      throw MurmurError("新版本签名证书与当前安装不一致，为防止系统权限丢失已中止替换")
    }

    return stagedApp
  }

  private nonisolated static func findAppBundle(in directory: URL) -> URL? {
    let direct = directory.appendingPathComponent("Murmur.app")
    if FileManager.default.fileExists(atPath: direct.path) { return direct }
    guard
      let entries = try? FileManager.default.contentsOfDirectory(
        at: directory,
        includingPropertiesForKeys: nil,
        options: [.skipsHiddenFiles]
      )
    else { return nil }
    for entry in entries {
      if entry.pathExtension == "app" { return entry }
      let nested = entry.appendingPathComponent("Murmur.app")
      if FileManager.default.fileExists(atPath: nested.path) { return nested }
    }
    return nil
  }

  private nonisolated static func runProcess(_ path: String, arguments: [String]) throws -> (
    status: Int32, stdout: String, stderr: String
  ) {
    let process = Process()
    process.executableURL = URL(fileURLWithPath: path)
    process.arguments = arguments
    let outPipe = Pipe()
    let errPipe = Pipe()
    process.standardOutput = outPipe
    process.standardError = errPipe
    try process.run()

    // Drain stdout & stderr concurrently so large stderr output can never deadlock a full pipe.
    final class DataBox: @unchecked Sendable {
      var data = Data()
    }
    let outBox = DataBox()
    let errBox = DataBox()
    let group = DispatchGroup()
    group.enter()
    DispatchQueue.global(qos: .userInitiated).async {
      outBox.data = outPipe.fileHandleForReading.readDataToEndOfFile()
      group.leave()
    }
    group.enter()
    DispatchQueue.global(qos: .userInitiated).async {
      errBox.data = errPipe.fileHandleForReading.readDataToEndOfFile()
      group.leave()
    }
    group.wait()
    process.waitUntilExit()
    return (
      process.terminationStatus,
      String(data: outBox.data, encoding: .utf8) ?? "",
      String(data: errBox.data, encoding: .utf8) ?? ""
    )
  }

  private nonisolated static func shellQuote(_ path: String) -> String {
    "'" + path.replacingOccurrences(of: "'", with: "'\\''") + "'"
  }

  private nonisolated static func launchAtomicSwapHelper(
    stagedAppURL: URL,
    targetAppURL: URL,
    cleanupRoot: URL,
    currentPID: Int32
  ) throws {
    let backupURL = targetAppURL.deletingLastPathComponent()
      .appendingPathComponent(".Murmur.backup-\(UUID().uuidString).app")

    let script = """
      pid=\(currentPID)
      staged=\(shellQuote(stagedAppURL.path))
      target=\(shellQuote(targetAppURL.path))
      backup=\(shellQuote(backupURL.path))
      cleanup=\(shellQuote(cleanupRoot.path))
      i=0
      while kill -0 "$pid" 2>/dev/null && [ "$i" -lt 80 ]; do
        sleep 0.1
        i=$((i + 1))
      done
      if mv "$target" "$backup" && mv "$staged" "$target"; then
        rm -rf "$backup" "$cleanup"
        /usr/bin/open -n "$target"
      else
        [ -e "$backup" ] && [ ! -e "$target" ] && mv "$backup" "$target"
        rm -rf "$cleanup"
        /usr/bin/open -n "$target"
      fi
      """

    let helper = Process()
    helper.executableURL = URL(fileURLWithPath: "/bin/sh")
    helper.arguments = ["-c", script]
    helper.standardOutput = FileHandle.nullDevice
    helper.standardError = FileHandle.nullDevice
    try helper.run()
  }
}
