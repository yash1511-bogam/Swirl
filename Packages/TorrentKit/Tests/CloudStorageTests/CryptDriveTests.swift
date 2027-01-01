import Foundation
import Testing
@testable import CloudStorage

/// An encrypted connection on top of simulated services: what the service gets is encrypted, and everything comes back
/// as it was, in parts, in ranges and after an interruption.
@Suite("Encrypted connections", .serialized, .timeLimit(.minutes(3)))
struct CryptDriveTests {
  enum Kind: String, CaseIterable, Sendable { case s3, webdav, smb }

  private static let s3 = SimulatedS3(host: "crypt.test")
  private static let smb = SimulatedSMB()
  private static let ready: Void = {
    SimulatedServices.add(s3, at: "crypt.test")
    SimulatedServices.add(SimulatedWebDAV(host: "crypt-dav.test", style: .nextcloud), at: "crypt-dav.test")
  }()

  /// Keys of their own, so that scrypt only runs where that's tested.
  static let cipher = CryptCipher(keys: (0..<80).map { UInt8(($0 * 7 + 3) & 0xFF) }, names: .standard, encryptsFolderNames: true, encoding: .base32)
  static let otherCipher = CryptCipher(keys: (0..<80).map { UInt8(($0 * 11 + 5) & 0xFF) }, names: .standard, encryptsFolderNames: true, encoding: .base32)

  private static func service(_ kind: Kind) -> any CloudDrive {
    _ = ready
    switch kind {
    case .s3:
      return S3Drive(
        CloudAccount(provider: .s3, name: "", values: [.keyID: "key", .secretKey: "good"]), bucket: "films",
        endpoint: EndpointFinder(host: "crypt.test", region: "auto"), partSize: 5 * 1_048_576)
    case .webdav:
      return WebDAVDrive(
        CloudAccount(provider: .webdav, name: "", values: [.host: "crypt-dav.test", .username: SimulatedWebDAV.user, .password: SimulatedWebDAV.password]),
        partSize: 5 * 1_048_576)
    case .smb:
      let values: [CloudField: String] = [.host: "nas.local", .share: "Media", .username: "alice", .password: "Wonder land"]
      return SMBDrive(CloudAccount(provider: .smb, name: "", values: values)) { _ in smb.connect() }
    }
  }

  private static func drive(_ kind: Kind = .s3, cipher: CryptCipher = cipher, folder: String = "") -> CryptDrive {
    CryptDrive(service(kind), cipher: cipher, folder: folder)
  }

  private static func pattern(_ count: Int, seed: Int = 1) -> Data { Data((0..<count).map { UInt8(truncatingIfNeeded: $0 &* 131 &+ seed &* 17 &+ ($0 >> 9)) }) }

  private static func upload(_ data: Data, to path: String, on drive: any CloudDrive) async throws -> CloudReceipt? {
    let writer = try await drive.write(to: path, size: Int64(data.count), resuming: nil) { _ in }
    do {
      try await writer.write(data)
      try await writer.finish()
    } catch {
      await writer.cancel()
      throw error
    }
    return await writer.receipt
  }

  private static func item(_ path: String, on drive: any CloudDrive) async throws -> CloudItem {
    try #require(try await drive.list(CloudPath.parent(path)).first { $0.path == path })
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

  @Test(arguments: Kind.allCases) func everySizeComesBackAndTheServiceSeesNoneOfIt(_ kind: Kind) async throws {
    let drive = Self.drive(kind)
    for (index, size) in [0, 1, 65_535, 65_536, 65_537, 7 * 65_536 + 3, 5 * 1_048_576 + 77].enumerated() {
      let data = Self.pattern(size, seed: index), path = "Sizes \(kind.rawValue)/Film \(index).mkv"
      let receipt = try await Self.upload(data, to: path, on: drive)
      if let receipt {
        #expect(receipt.path == path)
        #expect(receipt.size == Int64(size))
      }
      let item = try await Self.item(path, on: drive)
      #expect(item.size == Int64(size))
      #expect(try await Self.download(drive, item) == data)
      // At the service, the name and the contents are encrypted, and the size is rclone's.
      let place = try await drive.place(path, isFolder: false)
      #expect(!place.contains("Film") && !place.contains("Sizes"))
      let stored = try #require(try await drive.inner.list(CloudPath.parent(place)).first { $0.path == place })
      #expect(stored.size == CryptCipher.encryptedSize(Int64(size)))
      let encrypted = try await CloudFileReader.exactly(0..<CryptCipher.encryptedSize(Int64(size)), of: stored, on: drive.inner)
      #expect(Self.cipher.decrypt(encrypted) == data)
      if size >= 16 { #expect(encrypted.range(of: data.prefix(16)) == nil) }
    }
    try await drive.delete(CloudItem(path: "Sizes \(kind.rawValue)", isFolder: true))
    #expect(try await drive.list("").allSatisfy { $0.name != "Sizes \(kind.rawValue)" })
    await drive.close()
  }

  @Test func rangesAcrossChunkEdgesReadOnlyWhatsNeeded() async throws {
    let drive = Self.drive(), size = 3 * 65_536 + 1_000, data = Self.pattern(size, seed: 9)
    _ = try await Self.upload(data, to: "Ranges/clip.mp4", on: drive)
    let item = try await Self.item("Ranges/clip.mp4", on: drive)
    let ranges: [Range<Int>] = [0..<1, 65_535..<65_537, 65_530..<131_080, 131_071..<131_073, size - 1..<size, 1_000..<190_000, 0..<size]
    for range in ranges {
      #expect(try await drive.read(item, range: Int64(range.lowerBound)..<Int64(range.upperBound)) == data.subdata(in: range), "\(range)")
    }
    // Nothing beyond the end, and an empty range is nothing.
    #expect(try await drive.read(item, range: Int64(size)..<Int64(size + 10)).isEmpty)
    #expect(try await drive.read(item, range: 100..<100).isEmpty)
    #expect(try await drive.read(item, range: Int64(size - 5)..<Int64(size + 100)) == data.suffix(5))
    // Playing goes through the same reads.
    let reader = CloudFileReader(item, on: drive, size: Int64(size), block: 64 << 10)
    var copied = Data()
    while true {
      let part = try await reader.read(upTo: 50_000)
      if part.isEmpty { break }
      copied += part
    }
    await reader.close()
    #expect(copied == data)
    try await drive.delete(CloudItem(path: "Ranges", isFolder: true))
  }

  @Test func damagedChunksAreRefused() async throws {
    let drive = Self.drive(), data = Self.pattern(3 * 65_536 + 10, seed: 4)
    _ = try await Self.upload(data, to: "Damage/a.bin", on: drive)
    let item = try await Self.item("Damage/a.bin", on: drive)
    let key = try await drive.place("Damage/a.bin", isFolder: false)
    var stored = try #require(Self.s3.file(key))
    stored[32 + 65_552 + 100] ^= 0x01
    Self.s3.put(key, stored)
    // The first chunk is still the one that was sent; the second isn't.
    #expect(try await drive.read(item, range: 0..<1_000) == data.prefix(1_000))
    await #expect(throws: CloudError.damaged("a.bin")) { try await drive.read(item, range: 65_600..<65_700) }
    // A header that isn't rclone's.
    stored = try #require(Self.s3.file(key))
    stored[0] = 0x51
    Self.s3.put(key, stored)
    let other = Self.drive()
    await #expect(throws: CloudError.damaged("a.bin")) { try await other.read(item, range: 0..<10) }
    try await drive.delete(CloudItem(path: "Damage", isFolder: true))
  }

  @Test func otherPasswordsSeeNothingAndAreNoticed() async throws {
    let drive = Self.drive(folder: "Passwords"), wrong = Self.drive(cipher: Self.otherCipher, folder: "Passwords")
    try await drive.checkKeys()
    _ = try await Self.upload(Self.pattern(70_000), to: "Films/a.mkv", on: drive)
    _ = try await Self.upload(Self.pattern(10), to: "b.txt", on: drive)
    Self.s3.put("Passwords/plain.txt", Data("not encrypted".utf8))
    #expect(Set(try await drive.list("").map(\.path)) == ["Films", "b.txt"])
    #expect(drive.hiddenCount(in: "") == 1)
    #expect(try await wrong.list("").isEmpty)
    #expect(wrong.hiddenCount(in: "") == 3)
    await #expect(throws: CryptError.wrongPassword) { try await wrong.checkKeys() }
    try await drive.checkKeys()
    // Only names are wrong with obfuscation, and its contents don't open: also noticed.
    let obfuscating = CryptCipher(keys: (0..<80).map { UInt8(($0 * 7 + 3) & 0xFF) }, names: .obfuscate, encryptsFolderNames: true, encoding: .base32)
    let obfuscated = Self.drive(cipher: obfuscating, folder: "Obfuscated")
    _ = try await Self.upload(Self.pattern(1_000), to: "c.txt", on: obfuscated)
    let obfuscatingWrong = CryptCipher(keys: (0..<80).map { UInt8(($0 * 11 + 5) & 0xFF) }, names: .obfuscate, encryptsFolderNames: true, encoding: .base32)
    await #expect(throws: CryptError.wrongPassword) { try await Self.drive(cipher: obfuscatingWrong, folder: "Obfuscated").checkKeys() }
    for folder in ["Passwords", "Obfuscated"] { try await Self.drive().inner.delete(CloudItem(path: folder, isFolder: true)) }
  }

  @Test func foldersCanBeManagedByTheirNames() async throws {
    let drive = Self.drive(folder: "Managed")
    try await drive.createFolder("Shows")
    try await drive.createFolder("Archive")
    let data = Self.pattern(100_000, seed: 3)
    _ = try await Self.upload(data, to: "Shows/e1.mkv", on: drive)
    let renamed = try await drive.rename(try await Self.item("Shows/e1.mkv", on: drive), to: "e01.mkv")
    #expect(renamed.path == "Shows/e01.mkv")
    let moved = try await drive.move(renamed, to: "Archive")
    #expect(moved.path == "Archive/e01.mkv")
    _ = try await drive.copy(moved, to: "Shows")
    #expect(try await Self.download(drive, try await Self.item("Shows/e01.mkv", on: drive)) == data)
    #expect(try await Self.download(drive, try await Self.item("Archive/e01.mkv", on: drive)) == data)
    #expect(Set(try await drive.search("E01", in: "").map(\.path)) == ["Shows/e01.mkv", "Archive/e01.mkv"])
    await #expect(throws: CloudError.alreadyExists("e01.mkv")) { try await drive.copy(moved, to: "Shows") }
    #expect(!drive.capabilities.contains(.share))
    #expect(drive.capabilities.contains(.search))
    try await drive.delete(try await Self.item("Shows", on: drive))
    #expect(Set(try await drive.list("").map(\.path)) == ["Archive"])
    try await drive.inner.delete(CloudItem(path: "Managed", isFolder: true))
  }

  /// Four parts have to be on their way before the first is collected, so that there's a checkpoint, as in DriveTests.
  @Test func continuesAfterAnInterruption() async throws {
    var generator = SystemRandomNumberGenerator()
    var data = Data(capacity: 31_000_011)
    while data.count < 31_000_003 { Swift.withUnsafeBytes(of: generator.next()) { data.append(contentsOf: $0) } }
    data = data.prefix(31_000_003)
    let size = Int64(data.count)
    let first = Self.drive()
    let writer = try await first.write(to: "Again/file.bin", size: size, resuming: nil) { _ in }
    try await writer.write(data.prefix(24_000_000))
    try await Task.sleep(for: .seconds(1))
    let saved = try JSONEncoder().encode(try #require(await writer.checkpoint()))
    await first.close()  // As if the app quit: neither finished nor cancelled.

    let second = Self.drive()
    let next = try await second.write(to: "Again/file.bin", size: size, resuming: try JSONDecoder().decode(CloudCheckpoint.self, from: saved)) { _ in }
    let start = await next.start
    #expect(start > 0 && start <= 24_000_000)
    #expect(start % 65_536 == 0)
    try await next.write(Data(data.dropFirst(Int(start))))
    try await next.finish()
    #expect(try await Self.download(second, try await Self.item("Again/file.bin", on: second)) == data)
    try await second.delete(CloudItem(path: "Again", isFolder: true))
  }

  /// An upload that was left unfinished is listed for tidying up with its name here, where the connection's passwords decrypt
  /// it, while removing it still uses the name the service has. Other passwords leave the service's name.
  @Test func unfinishedUploadsShowTheirNames() async throws {
    let drive = Self.drive()
    do {
      let writer = try await drive.write(to: "Left/film one.mkv", size: 12_000_000, resuming: nil) { _ in }
      try await writer.write(Self.pattern(6_000_000, seed: 4))
      try await Task.sleep(for: .seconds(1))
    }
    await drive.close()  // As if the app quit: neither finished nor cancelled.
    let found = try await Self.drive().unfinishedUploads().uploads
    let upload = try #require(found.first { $0.shownPath == "Left/film one.mkv" })
    #expect(upload.name == "film one.mkv" && !upload.path.contains("film"))
    // Swirl's own notes of it, without asking the service, show the same name.
    #expect(drive.rememberedUploads.contains { $0.id == upload.id && $0.shownPath == "Left/film one.mkv" })
    let other = try await Self.drive(cipher: Self.otherCipher).unfinishedUploads().uploads.first { $0.id == upload.id }
    #expect(other?.shownPath == upload.path)
    try await Self.drive().remove(upload)
    #expect(try await Self.drive().unfinishedUploads().uploads.allSatisfy { $0.id != upload.id })
  }

  @Test func passwordsMakeTheKeysWithScrypt() async throws {
    let encryption = CloudEncryption(password: "correct horse battery staple", salt: "and pepper", folder: "/Vault/")
    let drive = try CryptDrive(Self.service(.s3), encryption)
    #expect(drive.settings.password.isEmpty)
    let data = Self.pattern(1_234)
    _ = try await Self.upload(data, to: "notes.txt", on: drive)
    let place = try await drive.place("notes.txt", isFolder: false)
    #expect(place.hasPrefix("Vault/") && !place.contains("notes"))
    let again = try CryptDrive(Self.service(.s3), encryption)
    #expect(try await Self.download(again, try await Self.item("notes.txt", on: again)) == data)
    var unsalted = encryption
    unsalted.salt = ""
    await #expect(throws: CryptError.wrongPassword) { try await CryptDrive(Self.service(.s3), unsalted).checkKeys() }
    #expect(throws: CryptError.noPassword) { try CryptDrive(Self.service(.s3), CloudEncryption(password: "")) }
    #expect(throws: CryptError.invalidFolder) { try CryptDrive(Self.service(.s3), CloudEncryption(password: "p", folder: "a/..")) }
    try await drive.inner.delete(CloudItem(path: "Vault", isFolder: true))
  }

  @Test func filesOnTheirWayKeepTheirNamesTaken() async throws {
    let drive = Self.drive(folder: "Waiting")
    let place = try await drive.place("clip.mp4", isFolder: false)
    Self.s3.put(place + ".part", Self.cipher.encrypt(Self.pattern(10), nonce: CryptWriter.randomNonce()))
    #expect(try await drive.list("").map(\.name) == ["clip.mp4.part"])
    #expect(try await drive.freeName(like: "clip.mp4") == "clip 2.mp4")
    try await drive.delete(try await Self.item("clip.mp4.part", on: drive))
    #expect(Self.s3.file(place + ".part") == nil)
    try await drive.inner.delete(CloudItem(path: "Waiting", isFolder: true))
  }

  @Test func namesThatGetTooLongAreRefused() async throws {
    let drive = Self.drive()
    let name = String(repeating: "n", count: 150) + ".mkv"
    await #expect(throws: CryptError.nameTooLong(name)) { _ = try await drive.write(to: name, size: 1, resuming: nil) { _ in } }
    await #expect(throws: CryptError.nameTooLong(name)) { try await drive.createFolder(name) }
  }

  /// A service may say that a file is about as large as the largest number. Reading its end is refused instead of overflowing.
  @Test func sizesNearTheLargestNumberAreRefused() async throws {
    let drive = CryptDrive(AllZeros(), cipher: Self.cipher)
    for size in [CryptCipher.decryptedSize(.max - 10), Int64.max] {
      let size = try #require(size)
      let item = CloudItem(path: "huge.bin", isFolder: false, size: size)
      await #expect(throws: CloudError.damaged("huge.bin")) { _ = try await drive.read(item, range: size - 10..<size) }
    }
    #expect(CryptCipher.encryptedSize(.max) == Int64.max)
  }
}

/// A service whose files are all zeros, whatever is asked for, so nothing in them decrypts.
private struct AllZeros: CloudDrive {
  func list(_ folder: String) async throws -> [CloudItem] { [] }
  func createFolder(_ path: String) async throws {}
  func delete(_ item: CloudItem) async throws {}
  func write(to path: String, size: Int64?, resuming checkpoint: CloudCheckpoint?, progress: @escaping @Sendable (Int64) -> Void) async throws
    -> any CloudWriter
  {
    throw CloudError.unsupported
  }
  func read(_ item: CloudItem, range: Range<Int64>) async throws -> Data { Data(count: range.count) }
}
