import Foundation
import Testing
@testable import CloudStorage

/// The servers that are given. They're outside the suite, because the suite's own condition can't refer to the suite.
enum FTPTestServers {
  struct Server: Sendable, CustomTestStringConvertible {
    let name: String
    let values: [CloudField: String]
    let security: FTPSecurity
    let speaksTLS13: Bool
    var testDescription: String { name }

    func drive(_ tls: FTPServer.TLSVersions = .best) -> FTPDrive { FTPDrive(CloudAccount(provider: .ftp, name: name, values: values), tls: tls) }
  }

  static let all: [Server] = {
    let environment = ProcessInfo.processInfo.environment
    var servers: [Server] = []
    if let parts = environment["FTP_TEST_SERVER"]?.split(separator: ":", maxSplits: 3).map(String.init), parts.count == 4 {
      let values: [CloudField: String] = [.host: parts[0], .port: parts[1], .username: parts[2], .password: parts[3], .security: FTPSecurity.none.rawValue]
      servers.append(Server(name: "ftp", values: values, security: .none, speaksTLS13: false))
    }
    for entry in (environment["FTP_TEST_SERVERS"] ?? "").split(whereSeparator: \.isWhitespace) {
      let pair = entry.split(separator: "=", maxSplits: 1).map(String.init)
      guard pair.count == 2, let address = URLComponents(string: pair[1]), let host = address.host, !host.isEmpty,
        let security = ["ftp": FTPSecurity.none, "ftpes": .explicitTLS, "ftps": .implicitTLS][address.scheme ?? ""]
      else { continue }
      var values: [CloudField: String] = [.host: host, .username: address.user ?? "anonymous", .password: address.password ?? "", .security: security.rawValue]
      if let port = address.port { values[.port] = "\(port)" }
      servers.append(Server(name: pair[0], values: values, security: security, speaksTLS13: security != .none && address.fragment != "tls12"))
    }
    return servers
  }()
}

/// Saves files on real FTP servers, with the client that every system has: ccurl.c and libcurl, here macOS's, or with
/// SWIRL_CURL_OPENSSL=1 the OpenSSL build of iOS (Scripts/build-curl.sh). There's no server on a Mac, so they only run when
/// some are given, as "name=address" with spaces between:
///   FTP_TEST_SERVERS="vsftpd=ftpes://swirl:secret@127.0.0.1:2121 pure-ftpd=ftps://swirl:secret@127.0.0.1:2990" swift test --filter FTPServerTests
/// ftp:// is plain, ftpes:// TLS after AUTH TLS, and ftps:// TLS from the first byte. "#tls12" after an address says that the
/// server doesn't speak TLS 1.3. Docs/BUILDING.md has the servers to try and how they're set up: each of them takes data only
/// in the TLS session of the commands. FTP_TEST_SERVER=127.0.0.1:2121:name:password is one plain server, as before.
@Suite("FTP servers", .enabled(if: !FTPTestServers.all.isEmpty), .serialized, .timeLimit(.minutes(3)))
struct FTPServerTests {
  typealias Server = FTPTestServers.Server

  /// A folder of its own for each test, so that a server can be used again and by several at once.
  private static func folder() -> String { "swirl-test-\(UUID().uuidString.prefix(8))" }

  private static func data(_ count: Int, _ step: Int) -> Data { Data((0..<count).map { UInt8(truncatingIfNeeded: $0 &* step) }) }

  @Test(arguments: FTPTestServers.all) func givesFilesTheirNameWhenTheyAreComplete(_ server: Server) async throws {
    let drive = server.drive(), folder = Self.folder(), data = Self.data(3_000_000, 7)
    for round in 1...2 {
      let writer = try await drive.write(to: "\(folder)/film.mp4", size: Int64(data.count), resuming: nil) { _ in }
      try await writer.write(data.prefix(2_000_000))
      try await Task.sleep(for: .milliseconds(500))
      #expect(try await drive.list(folder).map(\.name).contains("film.mp4") == (round == 2))
      try await writer.write(data.dropFirst(2_000_000))
      if round == 1 { try await writer.finish() } else {
        // The one that's there stays.
        await #expect(throws: CloudError.alreadyExists("film.mp4")) { try await writer.finish() }
        await writer.cancel()
      }
      let items = try await drive.list(folder)
      #expect(items.map(\.name) == ["film.mp4"] && items.first?.size == Int64(data.count))
    }
    #expect(try await drive.read(CloudItem(path: "\(folder)/film.mp4", isFolder: false), range: 0..<Int64(data.count)) == data)
    #expect(try await drive.read(CloudItem(path: "\(folder)/film.mp4", isFolder: false), range: 1_000..<1_100) == data[1_000..<1_100])
    let writer = try await drive.write(to: "\(folder)/other.mp4", size: nil, resuming: nil) { _ in }
    try await writer.write(data)
    await writer.cancel()
    #expect(try await drive.list(folder).map(\.name) == ["film.mp4"])
    try await drive.delete(CloudItem(path: folder, isFolder: true))
    #expect(try await !drive.list("").contains { $0.path == folder })
    await drive.close()
  }

  /// Names in UTF-8 come back as they went.
  @Test(arguments: FTPTestServers.all) func keepsNamesInUTF8(_ server: Server) async throws {
    let drive = server.drive(), folder = Self.folder(), name = "Ünïcødé 映画 фильм.mkv"
    let writer = try await drive.write(to: "\(folder)/\(name)", size: 3, resuming: nil) { _ in }
    try await writer.write(Data("abc".utf8))
    try await writer.finish()
    #expect(try await drive.list(folder).map(\.name) == [name])
    try await drive.delete(CloudItem(path: folder, isFolder: true))
    await drive.close()
  }

  /// A file that the server keeps otherwise than it was sent never gets its name, and goes: one that's cut, or that lost a
  /// part on the way, is noticed by its size, and one with a byte changed or a part kept as zeros by the server's own checksum,
  /// where it offers one. Without that, those get their name and say that only their size was compared, and reading them back
  /// finds the difference.
  @Test(arguments: FTPTestServers.all) func noticesWhatIsntWhatWasSent(_ server: Server) async throws {
    let drive = server.drive(), folder = Self.folder(), data = Self.data(300_000, 11)
    let compared = await drive.features().checksums.first
    let sums = Checksums.of(data, Set([Checksum.sha256] + (compared.map { [$0] } ?? [])))
    let sent = try #require(sums[.sha256])
    var changed = data, zeroed = data
    changed[150_000] ^= 0x20
    zeroed.replaceSubrange(100_000..<165_536, with: Data(count: 65_536))
    let cut = Data(data.prefix(299_000)), lost = Data(data.prefix(100_000)) + Data(data.dropFirst(165_536))
    for (kept, isNoticed) in [(cut, true), (lost, true), (changed, compared != nil), (zeroed, compared != nil)] {
      // What the server has of the file on its way, as if that was what it kept of what was sent.
      let writer = try await drive.write(to: "\(folder)/film.mp4.part", size: Int64(kept.count), resuming: nil) { _ in }
      try await writer.write(kept)
      try await writer.finish()
      if isNoticed {
        await #expect(throws: CloudError.damaged("film.mp4")) {
          _ = try await drive.publish("\(folder)/film.mp4", size: Int64(data.count), sums: sums, compared: compared)
        }
        #expect(try await drive.list(folder).isEmpty)
      } else {
        let receipt = try await drive.publish("\(folder)/film.mp4", size: Int64(data.count), sums: sums, compared: compared)
        #expect(receipt.path == "\(folder)/film.mp4" && receipt.verification == .sizeMatches)
        #expect(try await !drive.readBack(receipt.path, size: receipt.size, sha256: sent))
        try await drive.delete(CloudItem(path: receipt.path, isFolder: false))
      }
    }
    try await drive.delete(CloudItem(path: folder, isFolder: true))
    await drive.close()
  }

  /// Every listing, upload and download sends its data in the TLS session of the commands, which these servers insist on.
  @Test(arguments: FTPTestServers.all.filter { $0.security != .none })
  func continuesTLS12SessionsForData(_ server: Server) async throws { try await sendsAndReads(server.drive(.only12)) }

  @Test(
    .enabled(if: FTPServer.continuesTLS13, "This libcurl's TLS library can't continue TLS 1.3 sessions. Set SWIRL_CURL_OPENSSL=1 for iOS's."),
    arguments: FTPTestServers.all.filter { $0.speaksTLS13 })
  func continuesTLS13SessionsForData(_ server: Server) async throws { try await sendsAndReads(server.drive(.only13)) }

  /// Several files, each a few connections for data, on one connection for commands, then each read back and listed.
  private func sendsAndReads(_ drive: FTPDrive) async throws {
    let folder = Self.folder(), data = Self.data(200_000, 13)
    for round in 0..<3 {
      let writer = try await drive.write(to: "\(folder)/\(round).bin", size: Int64(data.count), resuming: nil) { _ in }
      try await writer.write(data)
      try await writer.finish()
      #expect(await writer.receipt?.size == Int64(data.count))
    }
    let items = try await drive.list(folder)
    #expect(items.map(\.name).sorted() == ["0.bin", "1.bin", "2.bin"])
    for item in items { #expect(try await drive.read(item, range: 0..<Int64(data.count)) == data) }
    try await drive.delete(CloudItem(path: folder, isFolder: true))
    await drive.close()
  }
}
