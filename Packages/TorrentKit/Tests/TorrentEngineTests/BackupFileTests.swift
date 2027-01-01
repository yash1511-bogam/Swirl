import Foundation
import Testing
@testable import TorrentCore
@testable import TorrentEngine

/// The backup file: its key from a password, its chunks, and what it does with files that are damaged or made to harm.
@Suite("Backup files")
struct BackupFileTests {
  private let folder = FileManager.default.temporaryDirectory.appending(path: "SwirlBackupFile-\(UUID().uuidString)", directoryHint: .isDirectory)
  /// Fast enough for tests, and still a real scrypt.
  private let cost = BackupKeyCost(logN: 10, r: 8, p: 1)

  private func hex(_ text: String) -> Data { Data(hexString: text.filter { !$0.isWhitespace })! }

  private func words(_ text: String) -> [UInt32] {
    let bytes = hex(text)
    return stride(from: 0, to: bytes.count, by: 4).map { offset in
      (0..<4).reduce(UInt32(0)) { $0 | UInt32(bytes[offset + $1]) << (8 * UInt32($1)) }
    }
  }

  // MARK: scrypt, with the test vectors of RFC 7914

  @Test func salsaCore() {
    var block = words(
      """
      7e879a214f3ec9867ca940e641718f26baee555b8c61c1b50df846116dcd3b1d
      ee24f319df9b3d8514121e4b5ac5aa3276021d2909c74829edebc68db8b8c25e
      """)
    block.withUnsafeMutableBufferPointer { Scrypt.salsa8($0.baseAddress!) }
    #expect(
      block
        == words(
          """
          a41f859c6608cc993b81cacb020cef05044b2181a2fd337dfd7b1c6396682f29
          b4393168e3c9e6bcfe6bc5b7a06d96bae424cc102c91745c24ad673dc7618f81
          """))
  }

  @Test func blockMix() {
    let input = words(
      """
      f7ce0b653d2d72a4108cf5abe912ffdd777616dbbb27a70e8204f3ae2d0f6fad
      89f68f4811d1e87bcc3bd7400a9ffd29094f0184639574f39ae5a1315217bcd7
      894991447213bb226c25b54da86370fbcd984380374666bb8ffcb5bf40c254b0
      67d27c51ce4ad5fed829c90b505a571b7f4d1cad6a523cda770e67bceaaf7e89
      """)
    var output = [UInt32](repeating: 0, count: 32)
    var scratch = [UInt32](repeating: 0, count: 16)
    input.withUnsafeBufferPointer { source in
      output.withUnsafeMutableBufferPointer { target in
        scratch.withUnsafeMutableBufferPointer { Scrypt.blockMix(source.baseAddress!, into: target.baseAddress!, r: 1, scratch: $0.baseAddress!) }
      }
    }
    #expect(
      output
        == words(
          """
          a41f859c6608cc993b81cacb020cef05044b2181a2fd337dfd7b1c6396682f29
          b4393168e3c9e6bcfe6bc5b7a06d96bae424cc102c91745c24ad673dc7618f81
          20edc975323881a80540f64c162dcd3c21077cfe5f8d5fe2b1a4168f953678b7
          7d3b3d803b60e4ab920996e59b4d53b65d2a225877d5edf5842cb9f14eefe425
          """))
  }

  @Test func roMix() {
    var block = words(
      """
      f7ce0b653d2d72a4108cf5abe912ffdd777616dbbb27a70e8204f3ae2d0f6fad
      89f68f4811d1e87bcc3bd7400a9ffd29094f0184639574f39ae5a1315217bcd7
      894991447213bb226c25b54da86370fbcd984380374666bb8ffcb5bf40c254b0
      67d27c51ce4ad5fed829c90b505a571b7f4d1cad6a523cda770e67bceaaf7e89
      """)
    let memory = UnsafeMutablePointer<UInt32>.allocate(capacity: 16 * 32)
    let scratch = UnsafeMutablePointer<UInt32>.allocate(capacity: 2 * 32 + 16)
    defer {
      memory.deallocate()
      scratch.deallocate()
    }
    block.withUnsafeMutableBufferPointer { Scrypt.roMix($0.baseAddress!, r: 1, n: 16, memory: memory, scratch: scratch) }
    #expect(
      block
        == words(
          """
          79ccc193629debca047f0b70604bf6b62ce3dd4a9626e355fafc6198e6ea2b46
          d58413673b99b029d665c357601fb426a0b2f4bba200ee9f0a43d19b571a9c71
          ef1142e65d5a266fddca832ce59faa7cac0b9cf1be2bffca300d01ee387619c4
          ae12fd4438f203a0e4e1c47ec314861f4e9087cb33396a6873e8f9d2539a4b8e
          """))
  }

  @Test func pbkdf2() {
    #expect(
      PBKDF2.sha256(password: Data("passwd".utf8), salt: Data("salt".utf8), iterations: 1, length: 64)
        == hex(
          """
          55ac046e56e3089fec1691c22544b605f94185216dde0465e68b9d57c20dacbc
          49ca9cccf179b645991664b39d77ef317c71b845b1e30bd509112041d3a19783
          """))
  }

  @Test func scryptVectors() {
    #expect(
      Scrypt.derive(password: Data(), salt: Data(), logN: 4, r: 1, p: 1, length: 64)
        == hex(
          """
          77d6576238657b203b19ca42c18a0497f16b4844e3074ae8dfdffa3fede21442
          fcd0069ded0948f8326a753a0fc81f17e8d3e0fb2e0d3628cf35e20c38d18906
          """))
    #expect(
      Scrypt.derive(password: Data("password".utf8), salt: Data("NaCl".utf8), logN: 10, r: 8, p: 16, length: 64)
        == hex(
          """
          fdbabe1c9d3472007856e7190d01e9fe7c6ad7cbc8237830e77376634b373162
          2eaf30d92e22a3886ff109279d9830dac727afb94a83ee6d8360cbdfa2cc0640
          """))
  }

  @Test func costLimits() {
    #expect(BackupKeyCost.standard.isAllowed)
    #expect(cost.isAllowed)
    // A file can't ask for gigabytes of memory, hours of work, or nothing at all.
    #expect(!BackupKeyCost(logN: 30, r: 8, p: 1).isAllowed)
    #expect(!BackupKeyCost(logN: 20, r: 8, p: 1).isAllowed)
    #expect(!BackupKeyCost(logN: 16, r: 8, p: 64).isAllowed)
    #expect(!BackupKeyCost(logN: 4, r: 1, p: 1).isAllowed)
    #expect(!BackupKeyCost(logN: 16, r: 0, p: 1).isAllowed)
    #expect(!BackupKeyCost(logN: -1, r: 8, p: 1).isAllowed)
  }

  // MARK: The file

  private func write(_ entries: [(BackupEntry.Kind, String, Data)], password: String?, name: String = "test.swirlbackup") throws -> URL {
    let url = folder.appending(path: name)
    let writer = try BackupWriter(at: url, about: BackupAbout(system: "macOS", appVersion: "1.0"), password: password, cost: cost)
    for entry in entries { try writer.add(entry.0, name: entry.1, data: entry.2, isSecret: entry.1.hasPrefix("secrets.")) }
    try writer.finish()
    return url
  }

  private func readAll(_ url: URL, password: String?) throws -> [BackupEntry] {
    var result: [BackupEntry] = []
    try BackupReader(url: url, password: password).forEach { result.append($0) }
    return result
  }

  /// Many entries, one larger than a chunk, and every kind there is.
  private var sample: [(BackupEntry.Kind, String, Data)] {
    var generator = SystemRandomNumberGenerator()
    let large = Data((0..<(BackupFormat.chunkSize * 2 + 12_345)).map { _ in UInt8.random(in: 0...255, using: &generator) })
    var entries: [(BackupEntry.Kind, String, Data)] = [(.manifest, "", Data("{}".utf8)), (.section, "settings.1", Data("settings".utf8))]
    for index in 0..<300 { entries.append((.transfer, "id\(index)", Data("state \(index)".utf8))) }
    entries.append((.torrent, "id299", large))
    entries.append((.value, "stats", Data()))
    return entries
  }

  @Test(arguments: [nil, "correct horse battery staple"]) func roundTrip(password: String?) throws {
    defer { try? FileManager.default.removeItem(at: folder) }
    let entries = sample
    let url = try write(entries, password: password)
    let read = try readAll(url, password: password)
    #expect(read.count == entries.count)
    for (written, back) in zip(entries, read) {
      #expect(back.kind == written.0)
      #expect(back.name == written.1)
      #expect(back.data == written.2)
    }
    #expect(try BackupReader(url: url, password: password).about.isEncrypted == (password != nil))
    // Nothing is left over next to it.
    #expect(try FileManager.default.contentsOfDirectory(atPath: folder.path) == ["test.swirlbackup"])
  }

  @Test func wrongPasswordIsTold() throws {
    defer { try? FileManager.default.removeItem(at: folder) }
    let url = try write(sample, password: "right")
    #expect(throws: BackupError.wrongPassword) { try BackupReader(url: url, password: "wrong") }
    #expect(throws: BackupError.needsPassword) { try BackupReader(url: url, password: nil) }
    // The same password in another Unicode form is the same password.
    let composed = try write([(.manifest, "", Data())], password: "Caf\u{E9}", name: "composed.swirlbackup")
    #expect(throws: Never.self) { try BackupReader(url: composed, password: "Cafe\u{301}") }
  }

  @Test func encryptedContentIsNotReadable() throws {
    defer { try? FileManager.default.removeItem(at: folder) }
    let secret = Data("a password that must not be seen".utf8)
    let url = try write([(.section, "secrets.cloud.1", secret)], password: "pass")
    let bytes = try Data(contentsOf: url)
    #expect(bytes.range(of: secret) == nil)
    #expect(bytes.range(of: Data("secrets.cloud.1".utf8)) == nil)
  }

  @Test func secretsNeedAPassword() throws {
    defer { try? FileManager.default.removeItem(at: folder) }
    let writer = try BackupWriter(at: folder.appending(path: "plain.swirlbackup"), about: BackupAbout(system: "iOS", appVersion: nil), password: nil, cost: cost)
    #expect(throws: BackupError.secretsNeedPassword) { try writer.add(.section, name: "secrets.cloud.1", data: Data("key".utf8), isSecret: true) }
    writer.discard()
    #expect(!FileManager.default.fileExists(atPath: folder.appending(path: "plain.swirlbackup").path))
  }

  /// Every byte after the head, changed in turn in a few places, and every way of cutting it off, is noticed.
  @Test(arguments: [nil, "pass"]) func damageIsNoticed(password: String?) throws {
    defer { try? FileManager.default.removeItem(at: folder) }
    let url = try write(sample, password: password)
    let original = try Data(contentsOf: url)
    let damaged = folder.appending(path: "damaged.swirlbackup")
    for offset in stride(from: original.count - 1, to: 200, by: -(original.count / 37)) {
      var copy = original
      copy[offset] ^= 0x41
      try copy.write(to: damaged)
      #expect(throws: (any Error).self, "A change at \(offset) went unnoticed") { _ = try readAll(damaged, password: password) }
    }
    for length in [original.count - 1, original.count - 17, original.count / 2, 40] {
      try original.prefix(length).write(to: damaged)
      #expect(throws: (any Error).self, "Cut at \(length), it went unnoticed") { _ = try readAll(damaged, password: password) }
    }
    var longer = original
    longer.append(0)
    try longer.write(to: damaged)
    #expect(throws: BackupError.damaged) { _ = try readAll(damaged, password: password) }
  }

  // MARK: Files made to harm

  private func file(head: String, chunks: Data = Data()) throws -> URL {
    let json = Data(head.utf8)
    let url = folder.appending(path: "hostile-\(UUID().uuidString).swirlbackup")
    try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    try (BackupFormat.magic + BackupFormat.uint32(json.count) + json + chunks).write(to: url)
    return url
  }

  @Test func hostileHeads() throws {
    defer { try? FileManager.default.removeItem(at: folder) }
    let salt = Data(repeating: 1, count: 16).base64EncodedString(), nonce = Data(repeating: 2, count: 8).base64EncodedString()
    let check = Data(repeating: 3, count: 16).base64EncodedString()
    // A key that would take a terabyte of memory isn't even tried.
    let greedy = try file(head: #"{"format":1,"created":0,"system":"x","lock":{"kdf":"scrypt","logN":33,"r":8,"p":1,"salt":"\#(salt)","nonce":"\#(nonce)","check":"\#(check)"}}"#)
    #expect(throws: BackupError.tooDemanding) { try BackupReader(url: greedy, password: "x") }
    let otherKDF = try file(head: #"{"format":1,"created":0,"system":"x","lock":{"kdf":"argon9","logN":12,"r":8,"p":1,"salt":"\#(salt)","nonce":"\#(nonce)","check":"\#(check)"}}"#)
    #expect(throws: BackupError.newerFormat) { try BackupReader(url: otherKDF, password: "x") }
    let shortSalt = try file(head: #"{"format":1,"created":0,"system":"x","lock":{"kdf":"scrypt","logN":12,"r":8,"p":1,"salt":"AA==","nonce":"\#(nonce)","check":"\#(check)"}}"#)
    #expect(throws: BackupError.damaged) { try BackupReader(url: shortSalt, password: "x") }
    let newer = try file(head: #"{"format":99,"created":0,"system":"x"}"#)
    #expect(throws: BackupError.newerFormat) { try BackupReader(url: newer, password: nil) }
    let garbage = try file(head: "not json")
    #expect(throws: BackupError.damaged) { try BackupReader(url: garbage, password: nil) }
    let notOurs = folder.appending(path: "photo.jpg")
    try Data([0xFF, 0xD8, 0xFF, 0xE0, 0, 0, 0, 0, 0, 0, 0, 0, 0]).write(to: notOurs)
    #expect(throws: BackupError.notABackup) { try BackupReader(url: notOurs, password: nil) }
    // A head that says it's huge.
    let huge = folder.appending(path: "huge.swirlbackup")
    try (BackupFormat.magic + BackupFormat.uint32(1 << 30) + Data("{}".utf8)).write(to: huge)
    #expect(throws: BackupError.damaged) { try BackupReader(url: huge, password: nil) }
  }

  @Test func hostileChunks() throws {
    defer { try? FileManager.default.removeItem(at: folder) }
    let head = #"{"format":1,"created":0,"system":"x"}"#
    // A chunk that claims to be larger than any chunk.
    let large = try file(head: head, chunks: BackupFormat.uint32(0x7FFF_FFFF) + Data(repeating: 0, count: 64))
    #expect(throws: BackupError.damaged) { _ = try readAll(large, password: nil) }
    // A short chunk that isn't the last, which would let a file keep the reader busy with tiny ones.
    let content = Data(repeating: 7, count: 10)
    let start = BackupFormat.magic + BackupFormat.uint32(head.utf8.count) + Data(head.utf8)
    let headHash = Hashing.sha256(start)
    let sealed = content + BackupFormat.digest(headHash, 0, false, content)
    let short = try file(head: head, chunks: BackupFormat.uint32(sealed.count) + sealed)
    #expect(throws: BackupError.damaged) { _ = try readAll(short, password: nil) }
    // An entry that says it's larger than an entry may be, in an otherwise well-made last chunk.
    var entry = Data([BackupEntry.Kind.section.rawValue]) + BackupFormat.uint16(0) + BackupFormat.uint32(BackupFormat.maximumEntry + 1)
    entry.append(Data(repeating: 1, count: 16))
    let last = entry + BackupFormat.digest(headHash, 0, true, entry)
    let greedy = try file(head: head, chunks: BackupFormat.uint32(last.count | 0x8000_0000) + last)
    #expect(throws: BackupError.damaged) { _ = try readAll(greedy, password: nil) }
    // A last chunk without the end, or with an end that counts wrongly.
    let lonely = Data([BackupEntry.Kind.section.rawValue]) + BackupFormat.uint16(0) + BackupFormat.uint32(0)
    let wrongEnd = lonely + Data([BackupEntry.Kind.end.rawValue]) + BackupFormat.uint16(0) + BackupFormat.uint32(13) + Data(#"{"entries":5}"#.utf8)
    for content in [lonely, wrongEnd] {
      let sealed = content + BackupFormat.digest(headHash, 0, true, content)
      let url = try file(head: head, chunks: BackupFormat.uint32(sealed.count | 0x8000_0000) + sealed)
      #expect(throws: BackupError.damaged) { _ = try readAll(url, password: nil) }
    }
    // An entry of a kind that a later version made is left out, and the rest is read.
    let later = Data([0x40]) + BackupFormat.uint16(0) + BackupFormat.uint32(1) + Data([9])
    let fine = later + Data([BackupEntry.Kind.end.rawValue]) + BackupFormat.uint16(0) + BackupFormat.uint32(13) + Data(#"{"entries":1}"#.utf8)
    let sealedFine = fine + BackupFormat.digest(headHash, 0, true, fine)
    let newer = try file(head: head, chunks: BackupFormat.uint32(sealedFine.count | 0x8000_0000) + sealedFine)
    #expect(try readAll(newer, password: nil).isEmpty)
  }

  @Test func folderMapping() {
    let map = FolderMap([
      FolderMapping(from: #"D:\Torrents"#, to: "/Volumes/Big/Torrents"), FolderMapping(from: #"D:\Torrents\Films"#, to: "/Users/me/Films"),
      FolderMapping(from: "/home/me/Downloads", to: "/Users/me/Downloads"),
    ])
    #expect(map.map(#"D:\Torrents\Music\Album"#) == "/Volumes/Big/Torrents/Music/Album")
    #expect(map.map(#"d:\torrents\films\Sintel"#) == "/Users/me/Films/Sintel")
    #expect(map.map("/home/me/Downloads/") == "/Users/me/Downloads")
    #expect(map.map(#"E:\Other"#) == nil)
    // A path can't climb out of the folder it's mapped to.
    #expect(map.map("/home/me/Downloads/../../etc") == "/Users/me/Downloads/etc")
    #expect(FolderMap.isWindowsPath(#"C:\Users"#))
    #expect(FolderMap.isWindowsPath(#"\\server\share"#))
    #expect(!FolderMap.isWindowsPath("/Users/me"))
  }
}
