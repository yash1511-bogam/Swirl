#if os(Android) || os(Linux)
import Crypto
import CryptoExtras
#else
import CryptoKit
#endif
import Foundation
import NetworkRoute
import Synchronization

/// The tools that media downloads use: yt-dlp, FFmpeg and QuickJS, which are part of the app.
/// Scripts/fetch-media-tools.sh puts them there.
///
/// Sites change often, and yt-dlp follows with new releases. When a download fails in a way a newer
/// yt-dlp might fix, that one is fetched and used from then on, so nobody has to wait for an app
/// update. It must match the checksum published with the release, in a list that yt-dlp signed.
public actor MediaTools {
  private struct Update: Codable {
    var version: String?
    var lastCheck: Date?
  }

  private static let releases = URL(string: "https://github.com/yt-dlp/yt-dlp/releases/")!
  private static let checkInterval: TimeInterval = 12 * 60 * 60

  /// Holds the tools. On Android it's the folder for native libraries, so there they're named like some.
  nonisolated let bundled: URL
  #if os(Android)
  nonisolated var ffmpeg: URL { bundled.appending(path: "libffmpeg.so") }
  /// Runs FFmpeg in a process that Android isolates, without the app's files and network: see Scripts/mobile-tools/sandbox.c.
  nonisolated var safeFFmpeg: URL { bundled.appending(path: "libffmpegsandbox.so") }
  nonisolated var javaScript: URL { bundled.appending(path: "libqjs.so") }
  private nonisolated var included: URL { bundled.appending(path: "libytdlp.so") }
  /// Runs yt-dlp in a process that Android isolates, and hands it only what its run may reach: see
  /// Scripts/mobile-tools/ytdlp-sandbox.c.
  nonisolated var safeYTDLP: URL { bundled.appending(path: "libytdlpsandbox.so") }
  #else
  nonisolated var ffmpeg: URL { bundled.appending(path: "ffmpeg") }
  #if os(macOS)
  /// Starts it with only the rights it's given: see Scripts/media-tools/ffmpeg.
  nonisolated var safeFFmpeg: URL { bundled.appending(path: "js/ffmpeg") }
  #elseif os(Linux)
  /// On Swirl Server, `ffmpeg` and `js/qjs` are Swirl's guard, which starts the system's FFmpeg and QuickJS with only the rights
  /// the variables of `MediaRunner.environment(_:)` give: see Packages/TorrentKit/Linux/CLinux/ToolGuard.c.
  nonisolated var safeFFmpeg: URL { ffmpeg }
  #else
  nonisolated var safeFFmpeg: URL { ffmpeg }
  #endif
  nonisolated var javaScript: URL { bundled.appending(path: "js/qjs") }
  private nonisolated var included: URL { bundled.appending(path: "yt-dlp/\(Self.build)") }
  #if os(Linux)
  /// Swirl's guard as yt-dlp (tools/ytdlp), which starts the program it's handed with only what the run may reach, from the
  /// variables of `MediaRunner.ytdlpEnvironment`: see Packages/TorrentKit/Linux/CLinux/ToolGuard.c.
  nonisolated var safeYTDLP: URL { bundled.appending(path: "ytdlp") }
  #endif
  #endif

  /// yt-dlp's own build for this system, which brings its Python: the file's name in its releases and among the tools.
  #if os(Linux) && arch(arm64)
  static let build = "yt-dlp_linux_aarch64"
  #elseif os(Linux)
  static let build = "yt-dlp_linux"
  #else
  static let build = "yt-dlp_macos"
  #endif
  private let updates: URL
  private var update: Update
  private var repair: Task<Bool, Never>?

  /// - Parameters:
  ///   - bundled: The tools inside the app.
  ///   - updates: Where a newer yt-dlp is kept.
  init(bundled: URL, updates: URL) {
    self.bundled = bundled
    self.updates = updates
    update =
      (try? Data(contentsOf: updates.appending(path: "update.json"))).flatMap { try? JSONDecoder().decode(Update.self, from: $0) } ?? Update()
  }

  #if os(macOS) || os(Linux)
  private var bundledVersion: String { Self.version(try? Data(contentsOf: bundled.appending(path: "yt-dlp/version"))) }

  /// The newest yt-dlp there is on this Mac or server, and what it needs to be told first. On a server that's Swirl's guard,
  /// told which yt-dlp to start: the newer one is only read and run there, never written.
  func ytdlp() throws -> (tool: URL, arguments: [String]) {
    var program = included
    if let version = update.version, Self.isNewer(version, than: bundledVersion) {
      let tool = updates.appending(path: "yt-dlp-\(version)/\(Self.build)")
      if FileManager.default.isExecutableFile(atPath: tool.path) { program = tool }
    }
    guard FileManager.default.isExecutableFile(atPath: program.path) else { throw MediaError.toolsMissing }
    #if os(Linux)
    guard FileManager.default.isExecutableFile(atPath: safeYTDLP.path) else { throw MediaError.toolsMissing }
    return (safeYTDLP, [program.path])
    #else
    return (program, [])
    #endif
  }
  #else
  /// It's the last file in the archive with yt-dlp's code.
  private lazy var bundledVersion: String = {
    #if os(Android)
    let archive = bundled.appending(path: "libmodules.so")
    #else
    let archive = bundled.appending(path: "modules.zip")
    #endif
    guard let file = try? FileHandle(forReadingFrom: archive), let size = try? file.seekToEnd() else { return "" }
    defer { try? file.close() }
    try? file.seek(toOffset: size > 400_000 ? size - 400_000 : 0)
    let end = (try? file.readToEnd()) ?? Data(), name = Data("yt-dlp.version".utf8)
    return Self.version(end.range(of: name).map { end[$0.upperBound...].prefix(10) })
  }()

  /// Python with the newest yt-dlp there is. A newer one than the app's is only its code, which goes first. On Android the
  /// program that starts it in an isolated process hands that on, open only for reading.
  func ytdlp() throws -> (tool: URL, arguments: [String]) {
    #if os(Android)
    guard FileManager.default.isExecutableFile(atPath: included.path), FileManager.default.isExecutableFile(atPath: safeYTDLP.path) else {
      throw MediaError.toolsMissing
    }
    let tool = safeYTDLP
    #else
    let tool = included
    #endif
    if let version = update.version, Self.isNewer(version, than: bundledVersion) {
      let code = updates.appending(path: "yt-dlp-\(version)/yt-dlp")
      if FileManager.default.fileExists(atPath: code.path) { return (tool, ["--modules", code.path]) }
    }
    return (tool, [])
  }
  #endif

  private static func version(_ data: Data?) -> String {
    String(decoding: data ?? Data(), as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
  }

  /// Versions are dates, such as 2026.12.12.
  static func isNewer(_ version: String, than other: String) -> Bool { version.compare(other, options: .numeric) == .orderedDescending }

  /// Fetches a newer yt-dlp if there is one. Returns whether it's worth trying again.
  /// - Parameter way: How it reaches GitHub: the route of `.mediaUpdates`, which the Mac's media service only has from the app.
  func updateAfterFailure(through way: MediaWay) async -> Bool {
    if let repair { return await repair.value }
    guard Date.now.timeIntervalSince(update.lastCheck ?? .distantPast) > Self.checkInterval else { return false }
    let task = Task { await fetchNewer(through: way) }
    repair = task
    defer { repair = nil }
    return await task.value
  }

  private func fetchNewer(through way: MediaWay) async -> Bool {
    let releases = ReleaseLoader(way)
    defer { releases.close() }
    do {
      let latest = try await latestVersion(releases)
      update.lastCheck = .now
      defer { save() }
      let current = update.version.map { Self.isNewer($0, than: bundledVersion) ? $0 : bundledVersion } ?? bundledVersion
      guard Self.isNewer(latest, than: current) else { return false }
      try await install(latest, releases)
      update.version = latest
      return true
    } catch {
      return false
    }
  }

  /// Removes copies that are no longer the newest. Called when nothing is running yet.
  func removeOldVersions() {
    let keep = update.version.flatMap { Self.isNewer($0, than: bundledVersion) ? "yt-dlp-\($0)" : nil }
    for item in (try? FileManager.default.contentsOfDirectory(at: updates, includingPropertiesForKeys: nil)) ?? []
    where item.lastPathComponent != "update.json" && item.lastPathComponent != keep { try? FileManager.default.removeItem(at: item) }
  }

  private func save() {
    try? FileManager.default.createDirectory(at: updates, withIntermediateDirectories: true)
    try? JSONEncoder().encode(update).write(to: updates.appending(path: "update.json"), options: .atomic)
  }

  // MARK: Fetching

  private func latestVersion(_ releases: ReleaseLoader) async throws -> String {
    // The "latest" page redirects to the newest release's tag.
    let (_, response) = try await releases.load(Self.releases.appending(path: "latest"), followingRedirects: false, limit: 64 << 10)
    guard let location = response.value(forHTTPHeaderField: "Location"), let url = URL(string: location),
      url.path.contains("/tag/"), url.lastPathComponent.allSatisfy({ $0.isNumber || $0 == "." })
    else { throw URLError(.badServerResponse) }
    return url.lastPathComponent
  }

  private func install(_ version: String, _ releases: ReleaseLoader) async throws {
    let release = Self.releases.appending(path: "download/\(version)/")
    #if os(macOS)
    let name = "yt-dlp_macos.zip"
    #elseif os(Linux)
    let name = Self.build
    #else
    let name = "yt-dlp"
    #endif
    let sums = try await smallFile(release.appending(path: "SHA2-256SUMS"), releases)
    let signature = try await smallFile(release.appending(path: "SHA2-256SUMS.sig"), releases)
    guard ReleaseSignature.isValid(signature, for: sums), ReleaseSignature.isRecent(signature, for: version) else { throw URLError(.cannotDecodeContentData) }
    let line = String(decoding: sums, as: UTF8.self).split(whereSeparator: \.isNewline).first { $0.hasSuffix(" " + name) }
    guard let checksum = line?.split(separator: " ").first else { throw URLError(.badServerResponse) }
    let work = updates.appending(path: "install-\(UUID().uuidString)")
    try FileManager.default.createDirectory(at: work, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: work) }
    let archive = work.appending(path: name)
    let (_, response) = try await releases.load(release.appending(path: name), followingRedirects: true, limit: Self.archiveLimit, to: archive)
    guard response.statusCode == 200, try Self.sha256(of: archive) == checksum.lowercased() else {
      throw URLError(.cannotDecodeContentData)
    }
    let destination = updates.appending(path: "yt-dlp-\(version)")
    try? FileManager.default.removeItem(at: destination)
    #if os(macOS)
    // Unpacked, then copied without the Intel code, which halves its size.
    try await Command.run("/usr/bin/ditto", ["-xk", archive.path, work.appending(path: "all").path])
    try await Command.run("/usr/bin/ditto", ["--arch", "arm64", work.appending(path: "all").path, work.appending(path: "arm").path])
    try FileManager.default.moveItem(at: work.appending(path: "arm"), to: destination)
    #else
    try FileManager.default.createDirectory(at: destination, withIntermediateDirectories: true)
    try FileManager.default.moveItem(at: archive, to: destination.appending(path: name))
    #if os(Linux)
    // On Linux it's the program itself.
    try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: destination.appending(path: name).path)
    #endif
    #endif
  }

  /// yt-dlp's largest download has some 40 MB. Much more is something else.
  static let archiveLimit = 256 << 20

  /// Reads one of a release's text files. They have a few kilobytes, so a large one is something else and is never read whole.
  private func smallFile(_ url: URL, _ releases: ReleaseLoader) async throws -> Data {
    let (data, response) = try await releases.load(url, followingRedirects: true, limit: 64 << 10)
    guard response.statusCode == 200 else { throw URLError(.badServerResponse) }
    return data
  }

  static func sha256(of file: URL) throws -> String {
    let handle = try FileHandle(forReadingFrom: file)
    defer { try? handle.close() }
    var hash = SHA256()
    while let chunk = try handle.read(upToCount: 1 << 20), !chunk.isEmpty { hash.update(data: chunk) }
    return hash.finalize().map { String(format: "%02x", $0) }.joined()
  }
}

/// Loads what `MediaTools` fetches from GitHub, the way of `.mediaUpdates`: what one page says without following where
/// it leads, and files with a limit on their size, written to disk while they arrive.
///
/// In the app, on iOS and Android, that's the app's route. The Mac's media service has none of its own: there everything goes
/// to the app's relay, which applies the app's route, through a relay of the service's own, which only knows that way.
final class ReleaseLoader: NSObject, URLSessionDataDelegate, Sendable {
  private struct Load {
    let follows: Bool
    let limit: Int
    let file: FileHandle?
    var data = Data()
    var count = 0
    var response: HTTPURLResponse?
    var isTooLarge = false
    let continuation: CheckedContinuation<(Data, HTTPURLResponse), any Error>
  }

  private let loads = Mutex<[ObjectIdentifier: Load]>([:])
  private let parts = Mutex<(sessions: RoutedURLSession?, relay: LocalRelay?)>((nil, nil))

  init(_ way: MediaWay) {
    super.init()
    #if os(macOS)
    let upstream = ProxyServer(kind: .http, host: "127.0.0.1", port: way.updates.port, username: way.updates.username, password: way.updates.password)
    let router = NetworkRouter(rules: RouteRules(everything: .proxy, proxy: upstream), watchesNetworks: false)
    let relay = LocalRelay(router: router)
    parts.withLock { $0 = (RoutedURLSession(.mediaUpdates, router: router, relay: relay, delegate: self), relay) }
    #else
    parts.withLock { $0 = (RoutedURLSession(.mediaUpdates, delegate: self), nil) }
    #endif
  }

  /// Lets go of the sessions, and of the service's relay.
  func close() {
    let (sessions, relay) = parts.withLock { parts in
      defer { parts = (nil, nil) }
      return parts
    }
    sessions?.invalidate()
    relay?.stop()
  }

  /// - Parameters:
  ///   - limit: How many bytes it may have. A larger answer is stopped while it arrives.
  ///   - file: Where it's written instead of being kept in memory.
  func load(_ url: URL, followingRedirects follows: Bool, limit: Int, to file: URL? = nil) async throws -> (Data, HTTPURLResponse) {
    guard let sessions = parts.withLock({ $0.sessions }) else { throw CancellationError() }
    var handle: FileHandle?
    if let file {
      guard FileManager.default.createFile(atPath: file.path, contents: nil) else { throw URLError(.cannotCreateFile) }
      handle = try FileHandle(forWritingTo: file)
    }
    defer { try? handle?.close() }
    let request = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 60)
    // It waits while the route isn't ready, and fails when it's off.
    let task = try await sessions.task(for: url) { $0.dataTask(with: request) }
    let key = ObjectIdentifier(task)
    return try await withTaskCancellationHandler {
      try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<(Data, HTTPURLResponse), any Error>) in
        loads.withLock { $0[key] = Load(follows: follows, limit: limit, file: handle, continuation: continuation) }
        task.resume()
        if Task.isCancelled, let load = loads.withLock({ $0.removeValue(forKey: key) }) {
          task.cancel()
          load.continuation.resume(throwing: CancellationError())
        }
      }
    } onCancel: {
      task.cancel()
    }
  }

  func urlSession(
    _ session: URLSession, dataTask: URLSessionDataTask, didReceive response: URLResponse,
    completionHandler: @escaping @Sendable (URLSession.ResponseDisposition) -> Void
  ) {
    let key = ObjectIdentifier(dataTask)
    let isFine = loads.withLock { loads in
      guard let limit = loads[key]?.limit else { return false }
      loads[key]?.response = response as? HTTPURLResponse
      guard response.expectedContentLength <= Int64(limit) else {
        loads[key]?.isTooLarge = true
        return false
      }
      return true
    }
    completionHandler(isFine ? .allow : .cancel)
  }

  func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive data: Data) {
    let key = ObjectIdentifier(dataTask)
    // Written outside the lock. The session's delegate calls come one at a time, so they stay in order.
    let file: FileHandle?? = loads.withLock { loads in
      guard let load = loads[key], !load.isTooLarge else { return nil }
      guard load.count + data.count <= load.limit else {
        loads[key]?.isTooLarge = true
        loads[key]?.data = Data()
        return nil
      }
      loads[key]?.count += data.count
      if load.file == nil { loads[key]?.data.append(data) }
      return .some(load.file)
    }
    guard let file else { return dataTask.cancel() }
    do {
      try file?.write(contentsOf: data)
    } catch {
      loads.withLock { $0[key]?.isTooLarge = true }
      dataTask.cancel()
    }
  }

  func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: (any Error)?) {
    guard let load = loads.withLock({ $0.removeValue(forKey: ObjectIdentifier(task)) }) else { return }
    if load.isTooLarge {
      load.continuation.resume(throwing: URLError(.dataLengthExceedsMaximum))
    } else if let error {
      load.continuation.resume(throwing: error)
    } else if let response = load.response ?? task.response as? HTTPURLResponse {
      load.continuation.resume(returning: (load.data, response))
    } else {
      load.continuation.resume(throwing: URLError(.badServerResponse))
    }
  }

  /// The release's files lead to where GitHub keeps them. The page of the newest one is only read for where it leads.
  func urlSession(
    _ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse, newRequest request: URLRequest,
    completionHandler: @escaping @Sendable (URLRequest?) -> Void
  ) {
    let follows = loads.withLock { $0[ObjectIdentifier(task)]?.follows } ?? false
    completionHandler(follows ? request : nil)
  }
}
