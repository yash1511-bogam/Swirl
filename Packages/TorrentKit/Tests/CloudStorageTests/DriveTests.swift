import CryptoKit
import Foundation
import Synchronization
import Testing
@testable import CloudStorage

/// Runs every driver from start to end. The web services are simulated in the test. SFTP talks to the
/// server program that comes with macOS, through a pipe instead of a network.
@Suite("Cloud drives", .serialized, .timeLimit(.minutes(2)))
struct DriveTests {
  enum Kind: String, CaseIterable, Sendable {
    case s3, backblaze, r2, gcs, azure, sftp
    /// Nextcloud, which takes files in parts, and a NAS, which takes each in one request.
    case webdav, webdavPlain
    /// A NAS with SMB, simulated in the test process.
    case smb
    /// The services that speak S3's language.
    var isS3: Bool { [.s3, .backblaze, .r2, .gcs].contains(self) }
  }

  private static let root = FileManager.default.temporaryDirectory.appending(path: "sftp-\(UUID().uuidString)")
  private static let s3 = SimulatedS3()
  private static let backblaze = SimulatedS3(host: "b2.test", keepsVersions: true, refusesChecksums: true, refusesConditions: true)
  private static let r2 = SimulatedS3(host: "r2.test", style: .cloudflare)
  private static let gcs = SimulatedS3(host: "gcs.test", style: .google)
  private static let smb = SimulatedSMB()
  private static let hosts: [Kind: String] = [
    .s3: "s3.test", .backblaze: "b2.test", .r2: "r2.test", .gcs: "gcs.test", .azure: "azure.test", .webdav: "dav.test", .webdavPlain: "nas.test",
  ]
  private static let ready: Void = {
    SimulatedServices.add(s3, at: "s3.test")
    SimulatedServices.add(backblaze, at: "b2.test")
    SimulatedServices.add(r2, at: "r2.test")
    SimulatedServices.add(gcs, at: "gcs.test")
    SimulatedServices.add(SimulatedAzure(), at: "azure.test")
    SimulatedServices.add(SimulatedWebDAV(host: "dav.test", style: .nextcloud), at: "dav.test")
    SimulatedServices.add(SimulatedWebDAV(host: "nas.test", style: .plain), at: "nas.test")
    try? FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
  }()

  private static func drive(_ kind: Kind, isWrong: Bool = false, bucket: String? = nil) -> any CloudDrive {
    _ = ready
    let secret = isWrong ? "d3Jvbmc=" : nil
    switch kind {
    case .s3:
      return S3Drive(
        CloudAccount(provider: .s3, name: "", values: [.keyID: "key", .secretKey: secret ?? "good"]), bucket: bucket ?? "films",
        endpoint: EndpointFinder(host: "s3.test", region: "auto"), partSize: 5 * 1_048_576)
    case .backblaze:
      return S3Drive(
        CloudAccount(provider: .backblaze, name: "", values: [.keyID: "key", .secretKey: secret ?? "good"]), bucket: bucket ?? "films",
        endpoint: EndpointFinder(host: "b2.test", region: "auto"), partSize: 5 * 1_048_576)
    case .r2:
      return S3Drive(
        CloudAccount(provider: .r2, name: "", values: [.keyID: "key", .secretKey: secret ?? "good"]), bucket: bucket ?? "films",
        endpoint: EndpointFinder(host: "r2.test", region: "auto"), partSize: 5 * 1_048_576)
    case .gcs:
      return S3Drive(
        CloudAccount(provider: .gcs, name: "", values: [.keyID: "key", .secretKey: secret ?? "good"]), bucket: bucket ?? "films",
        endpoint: EndpointFinder(host: "gcs.test", region: "auto"), partSize: 5 * 1_048_576)
    case .azure:
      return AzureDrive(
        CloudAccount(provider: .azure, name: "", values: [.accountName: "films", .secretKey: secret ?? SimulatedAzure.key, .bucket: bucket ?? "container"]),
        endpoint: "https://azure.test", partSize: 1_048_576)
    case .sftp:
      return SFTPDrive(CloudAccount(provider: .sftp, name: "")) { _ in
        try SSHSession.direct(URL(filePath: "/usr/libexec/sftp-server"), ["-d", root.path])
      }
    case .webdav, .webdavPlain:
      let address = kind == .webdav ? "dav.test" : "https://nas.test/dav"
      return WebDAVDrive(
        CloudAccount(provider: .webdav, name: "", values: [.host: address, .username: SimulatedWebDAV.user, .password: isWrong ? "wrong" : SimulatedWebDAV.password]),
        partSize: 5 * 1_048_576)
    case .smb:
      let values: [CloudField: String] = [.host: "nas.local", .share: "Media", .username: "alice", .password: isWrong ? "wrong" : "Wonder land"]
      return SMBDrive(CloudAccount(provider: .smb, name: "", values: values)) { _ in smb.connect() }
    }
  }

  private static func random(_ count: Int) -> Data {
    var generator = SystemRandomNumberGenerator()
    var data = Data(capacity: count + 8)
    while data.count < count { Swift.withUnsafeBytes(of: generator.next()) { data.append(contentsOf: $0) } }
    return data.prefix(count)
  }

  private static func download(_ drive: any CloudDrive, _ item: CloudItem) async throws -> Data {
    var data = Data()
    while let size = item.size, Int64(data.count) < size {
      let part = try await drive.read(item, range: Int64(data.count)..<min(Int64(data.count) + 3_000_000, size))
      try #require(!part.isEmpty)
      data += part
    }
    return data
  }

  @Test(arguments: Kind.allCases) func worksFromStartToEnd(_ kind: Kind) async throws {
    let drive = Self.drive(kind)
    #expect(try await drive.validate())
    #expect(try await drive.list("").isEmpty)

    // Folders, and names that need escaping everywhere.
    let folder = "Films & Séries/100% #1 + \"it's\" 🎬"
    try await drive.createFolder(folder)
    #expect(try await drive.list("").map(\.path) == ["Films & Séries"])
    let inside = try await drive.list("Films & Séries")
    #expect(inside.map { $0.path.precomposedStringWithCanonicalMapping } == [folder] && inside[0].isFolder)

    // An empty file, a small one, and one in several parts, written in uneven pieces while the network has hiccups.
    let sizes = ["empty.txt": 0, "small one.bin": 12_345, "large+big=100%.bin": 23_000_001]
    var contents: [String: Data] = [:]
    // The large one first, so that the hiccups meet what an upload asks at its start, too.
    for (name, size) in sizes.sorted(by: { $0.value > $1.value }) {
      let data = Self.random(size)
      contents[name] = data
      let counter = Counter()
      let writer = try await drive.write(to: folder + "/" + name, size: Int64(size), resuming: nil) { counter.set($0) }
      if size > 1_000_000, let host = Self.hosts[kind] { SimulatedServices.hiccups.withLock { $0[host] = 2 } }
      var rest = data[...]
      while !rest.isEmpty {
        let piece = Data(rest.prefix(Int.random(in: 1...900_000)))
        rest = rest.dropFirst(piece.count)
        try await writer.write(piece)
      }
      try await writer.finish()
      if size > 0 { #expect(counter.value == Int64(size)) }
    }
    let items = try await drive.list(folder)
    #expect(Set(items.map(\.name)) == Set(sizes.keys))
    for item in items {
      #expect(!item.isFolder && item.size == Int64(sizes[item.name] ?? -1) && item.modified != nil)
      #expect(try await Self.download(drive, item) == contents[item.name])
    }
    let large = try #require(items.first { $0.size ?? 0 > 1_000_000 }), original = try #require(contents[large.name])
    for start in [0, 4_999_999, 22_999_990] {
      let end = min(start + 70_000, 23_000_001)
      #expect(try await drive.read(large, range: Int64(start)..<Int64(end)) == original[start..<end])
    }

    try await drive.delete(large)
    #expect(try await drive.list(folder).count == 2)
    try await drive.delete(try #require(try await drive.list("").first))
    #expect(try await drive.list("").isEmpty)
    // Nothing is left where it can't be seen, either.
    if kind == .backblaze { #expect(Self.backblaze.storedVersions == 0) }
    await drive.close()
  }

  /// Backblaze keeps older versions, and files that were deleted by their name. Both would still take up space. Swirl never
  /// replaces a file, so the versions are made by someone else.
  @Test func deletesEveryVersion() async throws {
    let drive = Self.drive(.backblaze), hidden = Self.random(100)
    for _ in 1...5 { Self.backblaze.put("clip.mp4", hidden) }
    Self.backblaze.put("clip.mp4.txt", hidden)
    Self.backblaze.put("clip", hidden)
    try await drive.delete(CloudItem(path: "clip.mp4", isFolder: false))
    #expect(Set(try await drive.list("").map(\.path)) == ["clip", "clip.mp4.txt"])
    #expect(Self.backblaze.storedVersions == 2)
    for item in try await drive.list("") { try await drive.delete(item) }
    #expect(Self.backblaze.storedVersions == 0)
  }

  /// A WebDAV server without parts is left out: what it was sent can't be continued, so it starts again.
  @Test(arguments: Kind.allCases.filter { $0 != .webdavPlain }) func continuesAfterAnInterruption(_ kind: Kind) async throws {
    let data = Self.random(31_000_003), size = Int64(data.count)
    let first = Self.drive(kind)
    let writer = try await first.write(to: "again/file.bin", size: size, resuming: nil) { _ in }
    try await writer.write(data.prefix(24_000_000))
    try await Task.sleep(for: .seconds(1))
    let saved = try JSONEncoder().encode(try #require(await writer.checkpoint()))
    // Nobody should take the part that's there for the whole file.
    #expect(((try? await first.list("again")) ?? []).allSatisfy { $0.name != "file.bin" })
    await first.close()  // As if the app quit: neither finished nor cancelled.

    let second = Self.drive(kind)
    let next = try await second.write(to: "again/file.bin", size: size, resuming: try JSONDecoder().decode(CloudCheckpoint.self, from: saved)) { _ in }
    let start = await next.start
    #expect(start > 0 && start <= 24_000_000)
    try await next.write(Data(data.dropFirst(Int(start))))
    try await next.finish()
    // The checksums of the whole file went on from the checkpoint: those that Azure and Nextcloud state are compared.
    if [.azure, .webdav].contains(kind) { #expect(await next.verification == .checked) }
    let item = try #require(try await second.list("again").first)
    #expect(try await Self.download(second, item) == data)
    try await second.delete(CloudItem(path: "again", isFolder: true))
    await second.close()
  }

  @Test(arguments: Kind.allCases) func leavesNothingBehindWhenCancelled(_ kind: Kind) async throws {
    let drive = Self.drive(kind)
    let writer = try await drive.write(to: "gone/file.bin", size: 40_000_000, resuming: nil) { _ in }
    try await writer.write(Self.random(16_000_000))
    await writer.cancel()
    #expect((try? await drive.list("gone").isEmpty) ?? true)
    if let service = [Kind.s3: Self.s3, .backblaze: Self.backblaze, .r2: Self.r2, .gcs: Self.gcs][kind] { #expect(service.unfinishedUploads == 0) }
    for item in try await drive.list("") { try await drive.delete(item) }
    await drive.close()
  }

  @Test(arguments: Kind.allCases) func explainsProblems(_ kind: Kind) async throws {
    if kind != .sftp {
      await #expect(throws: CloudError.invalidCredentials) { _ = try await Self.drive(kind, isWrong: true).validate() }
    }
    if kind.isS3 || kind == .azure {
      await #expect(throws: CloudError.bucketNotFound("nowhere")) { _ = try await Self.drive(kind, bucket: "nowhere").list("") }
    }
    // S3 says that something is deleted even if it never existed.
    if !kind.isS3 {
      await #expect(throws: CloudError.notFound("nothing.bin")) { try await Self.drive(kind).delete(CloudItem(path: "nothing.bin", isFolder: false)) }
    }
  }

  /// A file, or a link, that someone else puts there while an upload is on its way. It used to be deleted. Now it stays,
  /// and the upload gets another free name.
  @Test func neverReplacesWhatIsOnTheServer() async throws {
    let drive = Self.drive(.sftp), file = Self.root.appending(path: "taken/film.bin"), data = Self.random(100_000)
    let writer = try await drive.write(to: "taken/film.bin", size: 100_000, resuming: nil) { _ in }
    try await writer.write(data)
    try Data("Mine".utf8).write(to: file)
    try await writer.finish()
    #expect(await writer.receipt?.path == "taken/film 2.bin")
    #expect(try String(contentsOf: file, encoding: .utf8) == "Mine")
    #expect(try Data(contentsOf: Self.root.appending(path: "taken/film 2.bin")) == data)
    #expect(try FileManager.default.contentsOfDirectory(atPath: file.deletingLastPathComponent().path).sorted() == ["film 2.bin", "film.bin"])
    try FileManager.default.removeItem(at: Self.root.appending(path: "taken/film 2.bin"))

    // Listings leave out links, so nobody can know that the name is taken.
    let link = file.deletingLastPathComponent().appending(path: "link.bin")
    try FileManager.default.createSymbolicLink(at: link, withDestinationURL: file)
    await #expect(throws: CloudError.alreadyExists("link.bin")) { _ = try await drive.write(to: "taken/link.bin", size: 1, resuming: nil) { _ in } }
    #expect(try FileManager.default.destinationOfSymbolicLink(atPath: link.path).hasSuffix("film.bin"))
    try FileManager.default.removeItem(at: file.deletingLastPathComponent())
    await drive.close()
  }

  /// Sends the whole file, whichever part was asked for.
  private struct Careless: SimulatedServices.Service {
    var data: Data
    var saysSize: Bool
    func answer(_ call: SimulatedServices.Call) -> SimulatedServices.Answer {
      .init(body: data, headers: saysSize ? ["Content-Length": "\(data.count)"] : [:])
    }
  }

  @Test(arguments: [false, true]) func takesNoMoreThanItAskedFor(saysSize: Bool) async throws {
    let small = Self.random(700_000), large = Self.random(6_000_000), item = CloudItem(path: "film.bin", isFolder: false)
    let drives: [any CloudDrive] = [
      S3Drive(
        CloudAccount(provider: .s3, name: "", values: [.keyID: "key", .secretKey: "good"]), bucket: "films",
        endpoint: EndpointFinder(host: "careless.test", region: "auto")),
      AzureDrive(
        CloudAccount(provider: .azure, name: "", values: [.accountName: "films", .secretKey: SimulatedAzure.key, .bucket: "container"]),
        endpoint: "https://careless.test"),
    ]
    let range: Range<Int64> = 100_000..<150_000
    SimulatedServices.add(Careless(data: small, saysSize: saysSize), at: "careless.test")
    for drive in drives { #expect(try await drive.read(item, range: range) == small[100_000..<150_000]) }

    SimulatedServices.add(Careless(data: large, saysSize: saysSize), at: "careless.test")
    let tooMuch = CloudError.server("The server sent much more than expected.")
    for drive in drives { await #expect(throws: tooMuch) { _ = try await drive.read(item, range: range) } }
  }

  /// Files of unknown size arrive everywhere.
  @Test func acceptsFilesOfUnknownSize() async throws {
    for kind in Kind.allCases {
      let drive = Self.drive(kind), data = Self.random(17_000_000)
      let writer = try await drive.write(to: "unknown.bin", size: nil, resuming: nil) { _ in }
      try await writer.write(data)
      try await writer.finish()
      let item = try #require(try await drive.list("").first { $0.name == "unknown.bin" })
      #expect(try await Self.download(drive, item) == data)
      try await drive.delete(item)
      await drive.close()
    }
  }
}

private final class Counter: Sendable {
  private let largest = Mutex<Int64>(0)
  var value: Int64 { largest.withLock { $0 } }
  func set(_ new: Int64) { largest.withLock { $0 = max($0, new) } }
}
