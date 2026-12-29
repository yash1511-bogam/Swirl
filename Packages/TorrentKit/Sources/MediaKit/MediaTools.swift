#if os(Android)
import Crypto
import CryptoExtras
#else
import CryptoKit
#endif
import Foundation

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
  /// Every app has its own rights there, and this is a program that the app started.
  nonisolated var safeFFmpeg: URL { ffmpeg }
  nonisolated var javaScript: URL { bundled.appending(path: "libqjs.so") }
  private nonisolated var included: URL { bundled.appending(path: "libytdlp.so") }
  #else
  nonisolated var ffmpeg: URL { bundled.appending(path: "ffmpeg") }
  #if os(macOS)
  /// Starts it with only the rights it's given: see Scripts/media-tools/ffmpeg.
  nonisolated var safeFFmpeg: URL { bundled.appending(path: "js/ffmpeg") }
  #else
  nonisolated var safeFFmpeg: URL { ffmpeg }
  #endif
  nonisolated var javaScript: URL { bundled.appending(path: "js/qjs") }
  private nonisolated var included: URL { bundled.appending(path: "yt-dlp/yt-dlp_macos") }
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

  #if os(macOS)
  private var bundledVersion: String { Self.version(try? Data(contentsOf: bundled.appending(path: "yt-dlp/version"))) }

  /// The newest yt-dlp there is on this Mac, and what it needs to be told first.
  func ytdlp() throws -> (tool: URL, arguments: [String]) {
    if let version = update.version, Self.isNewer(version, than: bundledVersion) {
      let tool = updates.appending(path: "yt-dlp-\(version)/yt-dlp_macos")
      if FileManager.default.isExecutableFile(atPath: tool.path) { return (tool, []) }
    }
    guard FileManager.default.isExecutableFile(atPath: included.path) else { throw MediaError.toolsMissing }
    return (included, [])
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

  /// Python with the newest yt-dlp there is. A newer one than the app's is only its code, which goes first.
  func ytdlp() throws -> (tool: URL, arguments: [String]) {
    #if os(Android)
    guard FileManager.default.isExecutableFile(atPath: included.path) else { throw MediaError.toolsMissing }
    #endif
    if let version = update.version, Self.isNewer(version, than: bundledVersion) {
      let code = updates.appending(path: "yt-dlp-\(version)/yt-dlp")
      if FileManager.default.fileExists(atPath: code.path) { return (included, ["--modules", code.path]) }
    }
    return (included, [])
  }
  #endif

  private static func version(_ data: Data?) -> String {
    String(decoding: data ?? Data(), as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
  }

  /// Versions are dates, such as 2026.12.12.
  static func isNewer(_ version: String, than other: String) -> Bool { version.compare(other, options: .numeric) == .orderedDescending }

  /// Fetches a newer yt-dlp if there is one. Returns whether it's worth trying again.
  func updateAfterFailure() async -> Bool {
    if let repair { return await repair.value }
    guard Date.now.timeIntervalSince(update.lastCheck ?? .distantPast) > Self.checkInterval else { return false }
    let task = Task { await fetchNewer() }
    repair = task
    defer { repair = nil }
    return await task.value
  }

  private func fetchNewer() async -> Bool {
    do {
      let latest = try await latestVersion()
      update.lastCheck = .now
      defer { save() }
      let current = update.version.map { Self.isNewer($0, than: bundledVersion) ? $0 : bundledVersion } ?? bundledVersion
      guard Self.isNewer(latest, than: current) else { return false }
      try await install(latest)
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

  private func latestVersion() async throws -> String {
    // The "latest" page redirects to the newest release's tag.
    let (_, response) = try await URLSession.shared.data(from: Self.releases.appending(path: "latest"), delegate: NoRedirects())
    guard let location = (response as? HTTPURLResponse)?.value(forHTTPHeaderField: "Location"), let url = URL(string: location),
      url.path.contains("/tag/"), url.lastPathComponent.allSatisfy({ $0.isNumber || $0 == "." })
    else { throw URLError(.badServerResponse) }
    return url.lastPathComponent
  }

  private func install(_ version: String) async throws {
    let release = Self.releases.appending(path: "download/\(version)/")
    #if os(macOS)
    let name = "yt-dlp_macos.zip"
    #else
    let name = "yt-dlp"
    #endif
    let sums = try await smallFile(release.appending(path: "SHA2-256SUMS"))
    let signature = try await smallFile(release.appending(path: "SHA2-256SUMS.sig"))
    guard ReleaseSignature.isValid(signature, for: sums), ReleaseSignature.isRecent(signature, for: version) else { throw URLError(.cannotDecodeContentData) }
    let line = String(decoding: sums, as: UTF8.self).split(whereSeparator: \.isNewline).first { $0.hasSuffix(" " + name) }
    guard let checksum = line?.split(separator: " ").first else { throw URLError(.badServerResponse) }
    let work = updates.appending(path: "install-\(UUID().uuidString)")
    try FileManager.default.createDirectory(at: work, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: work) }
    let (file, response) = try await URLSession.shared.download(from: release.appending(path: name))
    let archive = work.appending(path: name)
    try FileManager.default.moveItem(at: file, to: archive)
    guard (response as? HTTPURLResponse)?.statusCode == 200, try Self.sha256(of: archive) == checksum.lowercased() else {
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
    #endif
  }

  /// Reads one of a release's text files. They have a few kilobytes, so a large one is something else and is never read whole.
  private func smallFile(_ url: URL) async throws -> Data {
    let (file, response) = try await URLSession.shared.download(from: url)
    defer { try? FileManager.default.removeItem(at: file) }
    let handle = try FileHandle(forReadingFrom: file), limit = 64 << 10
    defer { try? handle.close() }
    guard (response as? HTTPURLResponse)?.statusCode == 200, let data = try handle.read(upToCount: limit + 1), data.count <= limit else {
      throw URLError(.badServerResponse)
    }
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

private final class NoRedirects: NSObject, URLSessionTaskDelegate {
  func urlSession(
    _ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse, newRequest request: URLRequest
  ) async -> URLRequest? { nil }
}
