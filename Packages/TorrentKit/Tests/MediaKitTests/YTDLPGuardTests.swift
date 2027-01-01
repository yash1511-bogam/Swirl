#if os(Linux)
import CLinux
import Foundation
import Testing

/// Swirl Server starts yt-dlp through its guard (Packages/TorrentKit/Linux/CLinux/ToolGuard.c, as tools/ytdlp). What a run may
/// reach comes from its environment, which the engine makes; these check what the guard makes of it, before the kernel's limits
/// apply: what it refuses, which paths it keeps, and that yt-dlp is started with nothing of the engine's.
@Suite("yt-dlp's guard on Linux", .timeLimit(.minutes(1)))
struct YTDLPGuardTests {
  static let relay = "http://mediaTools:secret@127.0.0.1:41000"
  #if arch(arm64)
  static let build = "yt-dlp_linux_aarch64"
  #else
  static let build = "yt-dlp_linux"
  #endif

  /// Folders and files as a run has them: its own folder, the download's, the cache, a lookup and yt-dlp's program.
  struct Run {
    let root: String
    var scratch: String { root + "/Scratch" }
    var folder: String { root + "/Unfinished" }
    var cache: String { root + "/Cache" }
    var lookup: String { root + "/Lookups/lookup" }
    var program: String { root + "/yt-dlp/" + YTDLPGuardTests.build }

    init() throws {
      let url = FileManager.default.temporaryDirectory.appending(path: "ytdlp-guard-\(UUID().uuidString)", directoryHint: .isDirectory)
      try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
      root = try #require(realpath(url.path, nil).map { pointer in
        defer { free(pointer) }
        return String(cString: pointer)
      })
      for name in ["Scratch", "Unfinished", "Cache", "Lookups", "yt-dlp"] {
        try FileManager.default.createDirectory(atPath: root + "/" + name, withIntermediateDirectories: true)
      }
      _ = FileManager.default.createFile(atPath: lookup, contents: Data("{}".utf8))
      _ = FileManager.default.createFile(atPath: program, contents: Data("#!/bin/sh\n".utf8), attributes: [.posixPermissions: 0o755])
      // Set again, because createFile may leave out the mode where Foundation is the one for Linux.
      try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: program)
    }

    func remove() { try? FileManager.default.removeItem(atPath: root) }
  }

  struct Policy {
    var proxy: String?
    var program: String?
    var scratch: String?
    var folder: String?
    var cache: String?
    var input: String?
    var seconds: Int
  }

  enum Outcome {
    case allowed(Policy, environment: [String])
    case refused(String)

    var isRefused: Bool {
      if case .refused = self { return true }
      return false
    }

    var policy: Policy? {
      if case .allowed(let policy, _) = self { return policy }
      return nil
    }

    var environment: [String] {
      if case .allowed(_, let environment) = self { return environment }
      return []
    }
  }

  /// What the guard makes of these, and the environment it starts yt-dlp with out of `environment`.
  static func guarded(
    proxy: String? = relay, program: String?, scratch: String?, folder: String? = nil, cache: String? = nil, input: String? = nil,
    seconds: String? = nil, environment: [String] = []
  ) -> Outcome {
    let variables = [proxy, program, scratch, folder, cache, input, seconds].map { $0.map { strdup($0)! } }
    let given = environment.map { strdup($0)! }
    let why = UnsafeMutablePointer<CChar>.allocate(capacity: 512)
    let storage = UnsafeMutablePointer<CChar>.allocate(capacity: 6 * 4096)
    let texts = UnsafeMutablePointer<CChar>.allocate(capacity: 3 * 4096 + 64)
    defer {
      for variable in variables { free(variable) }
      for text in given { free(text) }
      why.deallocate()
      storage.deallocate()
      texts.deallocate()
    }
    var policy = swirl_guard_ytdlp_policy()
    let made = swirl_guard_ytdlp_policy_from(
      variables[0], variables[1], variables[2], variables[3], variables[4], variables[5], variables[6], &policy, storage, 6 * 4096, why, 512)
    guard made == 0 else { return .refused(String(cString: why)) }
    func text(_ pointer: UnsafePointer<CChar>?) -> String? { pointer.map { String(cString: $0) } }
    let kept = Policy(
      proxy: text(policy.proxy), program: text(policy.program), scratch: text(policy.scratch), folder: text(policy.folder),
      cache: text(policy.cache), input: text(policy.input), seconds: policy.seconds)
    var list: [UnsafePointer<CChar>?] = given.map { Optional(UnsafePointer($0)) } + [nil]
    var result = [UnsafePointer<CChar>?](repeating: nil, count: 64)
    let count = list.withUnsafeMutableBufferPointer { swirl_guard_ytdlp_environment($0.baseAddress, &policy, &result, 64, texts, 3 * 4096 + 64) }
    guard count >= 0 else { return .refused("no room") }
    return .allowed(kept, environment: result[..<Int(count)].map { String(cString: $0!) })
  }

  @Test("yt-dlp only goes out through the relay")
  func onlyTheRelay() throws {
    let run = try Run()
    defer { run.remove() }
    #expect(Self.guarded(proxy: nil, program: run.program, scratch: run.scratch).isRefused)
    #expect(Self.guarded(proxy: "http://proxy.example:3128", program: run.program, scratch: run.scratch).isRefused)
    #expect(Self.guarded(proxy: "socks5h://127.0.0.1:41000", program: run.program, scratch: run.scratch).isRefused)
    // An "@" after the path would leave yt-dlp another host than the relay.
    #expect(Self.guarded(proxy: "http://evil.example/@127.0.0.1:41000", program: run.program, scratch: run.scratch).isRefused)
    #expect(Self.guarded(program: run.program, scratch: run.scratch).policy?.proxy == Self.relay)
  }

  @Test("Only yt-dlp's own build is started")
  func onlyItsBuild() throws {
    let run = try Run()
    defer { run.remove() }
    #expect(Self.guarded(program: "/bin/sh", scratch: run.scratch).isRefused)
    #expect(Self.guarded(program: nil, scratch: run.scratch).isRefused)
    #expect(Self.guarded(program: "yt-dlp/" + Self.build, scratch: run.scratch).isRefused)
    // A file of that name that can't be run isn't it either.
    let other = run.root + "/Cache/" + Self.build
    _ = FileManager.default.createFile(atPath: other, contents: Data(), attributes: [.posixPermissions: 0o644])
    #expect(Self.guarded(program: other, scratch: run.scratch).isRefused)
    // A link to it is followed: the kernel's rules hold for the file itself.
    let link = run.root + "/Scratch/" + Self.build
    try FileManager.default.createSymbolicLink(atPath: link, withDestinationPath: run.program)
    #expect(Self.guarded(program: link, scratch: run.root + "/Cache").policy?.program == run.program)
  }

  @Test("Its own folder is needed, and every folder has to be one")
  func folders() throws {
    let run = try Run()
    defer { run.remove() }
    #expect(Self.guarded(program: run.program, scratch: nil).isRefused)
    #expect(Self.guarded(program: run.program, scratch: "/").isRefused)
    #expect(Self.guarded(program: run.program, scratch: "Scratch").isRefused)
    #expect(Self.guarded(program: run.program, scratch: run.root + "/Missing").isRefused)
    #expect(Self.guarded(program: run.program, scratch: run.lookup).isRefused)
    #expect(Self.guarded(program: run.program, scratch: run.scratch, folder: run.lookup).isRefused)
    #expect(Self.guarded(program: run.program, scratch: run.scratch, cache: "/").isRefused)
    #expect(Self.guarded(program: run.program, scratch: run.scratch, input: run.folder).isRefused)
    #expect(Self.guarded(program: run.program, scratch: run.scratch, input: run.root + "/Lookups/missing").isRefused)

    let policy = try #require(
      Self.guarded(program: run.program, scratch: run.scratch + "/../Scratch", folder: run.folder, cache: run.cache, input: run.lookup).policy)
    #expect(policy.scratch == run.scratch)
    #expect(policy.folder == run.folder)
    #expect(policy.cache == run.cache)
    #expect(policy.input == run.lookup)
    // Without them, there's nothing more it may write or read.
    let least = try #require(Self.guarded(program: run.program, scratch: run.scratch).policy)
    #expect(least.folder == nil && least.cache == nil && least.input == nil)
  }

  @Test("Processor time is limited")
  func time() throws {
    let run = try Run()
    defer { run.remove() }
    #expect(Self.guarded(program: run.program, scratch: run.scratch).policy?.seconds == Int(SWIRL_GUARD_YTDLP_SECONDS))
    #expect(Self.guarded(program: run.program, scratch: run.scratch, seconds: "600").policy?.seconds == 600)
    for wrong in ["0", "-5", "ten", "600s", "86401", "99999999999999999999"] {
      #expect(Self.guarded(program: run.program, scratch: run.scratch, seconds: wrong).isRefused, "\(wrong)")
    }
  }

  @Test("yt-dlp starts with nothing of the engine's")
  func environment() throws {
    let run = try Run()
    defer { run.remove() }
    let engine = "/var/lib/swirl"
    let given = [
      "HOME=\(engine)", "TMPDIR=/var/cache/swirl", "PATH=/opt/evil:/usr/bin", "LANG=de_DE.UTF-8", "TZ=Europe/Berlin", "PYTHONUTF8=1",
      "http_proxy=\(Self.relay)", "https_proxy=\(Self.relay)", "HTTPS_PROXY=\(Self.relay)", "all_proxy=http://other.example:8080",
      "no_proxy=localhost,127.0.0.1,::1", "SWIRL_ADDRESS=localhost:41000", "SWIRL_SECURE=yes", "SWIRL_FOLDER=\(run.folder)",
      "SWIRL_SCRATCH=\(run.scratch)", "SWIRL_CACHE=\(run.cache)", "SWIRL_READ=\(run.lookup)",
      "URLSessionCertificateAuthorityInfoFile=\(engine)/certificates.pem", "SWIRL_LIBRARY=\(engine)/Library.sqlite", "LD_PRELOAD=/tmp/evil.so",
      "PYTHONPATH=\(engine)", "CREDENTIALS_DIRECTORY=/run/credentials/swirl.service", "NOTIFY_SOCKET=/run/systemd/notify",
      "not a variable",
    ]
    let outcome = Self.guarded(program: run.program, scratch: run.scratch, folder: run.folder, cache: run.cache, input: run.lookup, environment: given)
    let environment = outcome.environment
    #expect(!outcome.isRefused)
    #expect(
      environment == [
        "PATH=/usr/bin:/bin", "HOME=\(run.scratch)", "TMPDIR=\(run.scratch)", "LANG=de_DE.UTF-8", "TZ=Europe/Berlin", "PYTHONUTF8=1",
        "http_proxy=\(Self.relay)", "https_proxy=\(Self.relay)", "HTTPS_PROXY=\(Self.relay)", "SWIRL_ADDRESS=localhost:41000", "SWIRL_SECURE=yes",
        "SWIRL_FOLDER=\(run.folder)",
      ])
    #expect(!environment.contains { $0.contains(engine) || $0.contains("credentials") || $0.contains("evil") })
    // A folder that isn't in the policy isn't handed on either.
    let lookup = Self.guarded(program: run.program, scratch: run.scratch, environment: ["SWIRL_FOLDER=", "LANG=C.UTF-8"]).environment
    #expect(lookup == ["PATH=/usr/bin:/bin", "HOME=\(run.scratch)", "TMPDIR=\(run.scratch)", "LANG=C.UTF-8"])
  }
}
#endif
