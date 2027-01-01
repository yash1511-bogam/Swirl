import CryptoKit
import Foundation
import Testing
@testable import CloudStorage

/// The same steps as in the Secure Enclave, which GitHub's Macs may not have.
private struct SoftwareKeys: VaultKeys {
  func make() throws -> (key: Data, encapsulated: Data, secret: SymmetricKey) {
    let key = try MLKEM1024.PrivateKey()
    let result = try key.publicKey.encapsulate()
    return (key.seedRepresentation, result.encapsulated, result.sharedSecret)
  }
  func open(_ encapsulated: Data, with key: Data) throws -> SymmetricKey {
    try MLKEM1024.PrivateKey(seedRepresentation: key, publicKey: nil).decapsulate(encapsulated)
  }
}

@Suite("Encrypted file")
struct SecretFileTests {
  private let url = FileManager.default.temporaryDirectory.appending(path: "vault-\(UUID().uuidString)")
  private let accounts = [
    CloudAccount(provider: .backblaze, name: "Holiday films", values: [.keyID: "K005visible", .secretKey: "K005topsecret", .bucket: "my-bucket"])
  ]

  private func check(_ keys: any VaultKeys) throws {
    defer { try? FileManager.default.removeItem(at: url) }
    let file = SecretFile<[CloudAccount]>(url: url, keys: keys)
    #expect(try file.load() == nil)
    try file.save(accounts)
    #expect(try file.load() == accounts)

    // Nothing about the account can be read from the file, not even its name.
    let first = try Data(contentsOf: url)
    for text in ["Holiday", "K005", "topsecret", "my-bucket", "backblaze"] { #expect(first.range(of: Data(text.utf8)) == nil) }
    #expect(try FileManager.default.attributesOfItem(atPath: url.path)[.posixPermissions] as? Int == 0o600)

    // Every save uses a new key.
    try file.save(accounts)
    let second = try Data(contentsOf: url)
    #expect(first != second)

    // A single changed byte is noticed.
    for position in [second.count / 4, second.count / 2, second.count - 60] {
      var damaged = second
      damaged[position] ^= 1
      try damaged.write(to: url)
      #expect(throws: CloudError.vaultDamaged) { try file.load() }
    }
  }

  @Test func hidesEverythingThatSignsIn() {
    let shown: Set<CloudField> = [.region, .bucket, .host, .port, .security, .share, .folder]
    for field in CloudField.allCases { #expect(field.isCredential == !shown.contains(field)) }
    // Whatever is hidden while it's typed also stays hidden afterwards.
    #expect(CloudField.allCases.allSatisfy { !$0.isSecret || $0.isCredential })
  }

  @Test func protectsAccounts() throws { try check(SoftwareKeys()) }
  @Test(.enabled(if: SecureEnclave.isAvailable)) func protectsAccountsWithTheSecureEnclave() throws { try check(DeviceKeys()) }
}

@Suite("Cloud protocols")
struct CloudProtocolTests {
  /// The worked example in Amazon's documentation.
  @Test func signsLikeAmazon() throws {
    let request = try S3Signer(keyID: "AKIAIOSFODNN7EXAMPLE", secret: "wJalrXUtnFEMI/K7MDENG/bPxRfiCYEXAMPLEKEY", region: "us-east-1").request(
      "GET", endpoint: #require(URL(string: "https://examplebucket.s3.amazonaws.com")), path: "test.txt", headers: ["range": "bytes=0-9"],
      payloadHash: "e3b0c44298fc1c149afbf4c8996fb92427ae41e4649b934ca495991b7852b855", date: Date(timeIntervalSince1970: 1_369_353_600))
    #expect(
      request.value(forHTTPHeaderField: "Authorization")?.hasSuffix("Signature=f0e8bdb87c964420e857bd35b5d6ed310bd44f0170aba48dd91039c6036bdb41") == true)
  }

  @Test func readsFTPListings() {
    let machine = FTPListing.machine(
      "type=cdir;modify=20260102030405; .\r\ntype=dir;modify=20260102030405; My Films\r\ntype=file;size=1234;modify=20260102030405; a b;c.mp4\r\n", in: "x")
    #expect(machine.map(\.path) == ["x/My Films", "x/a b;c.mp4"])
    #expect(machine.map(\.size) == [nil, 1234])
    #expect(machine[1].modified == Date(timeIntervalSince1970: 1_767_323_045))
    let unix = FTPListing.unix(
      "total 8\r\ndrwxr-xr-x 2 me staff 64 Jan 2 03:04 My Films\r\n-rw-r--r-- 1 me staff 1234 Jan  2  2025 a  b.mp4\r\nlrwxr-xr-x 1 me staff 9 Jan 2 03:04 l -> x\r\n", in: "")
    #expect(unix.map(\.path) == ["My Films", "a  b.mp4"] || unix.map(\.path) == ["My Films", "a b.mp4"])
    #expect(unix[1].size == 1234)
  }

  @Test func neverReplacesAFile() {
    #expect(CloudPath.available("Clip.mp4", among: ["clip.mp4", "Clip 2.mp4"]) == "Clip 3.mp4")
    #expect(CloudPath.available("Clip.mp4", among: ["Other.mp4"]) == "Clip.mp4")
    #expect(!CloudPath.isValidName("a/b") && !CloudPath.isValidName("..") && !CloudPath.isValidName("a\r\nDELE b") && CloudPath.isValidName("é 🎬.mkv"))
  }

  @Test func keepsWithinTheNumberOfParts() {
    let mega: Int64 = 1_048_576
    #expect(S3Drive.partSize(for: 100 * mega, smallest: 8 * mega, atMost: 10_000) == 8 * mega)
    for size in [80_000 * mega, 400_000 * mega, 5_000_000 * mega] {
      let part = S3Drive.partSize(for: size, smallest: 8 * mega, atMost: 10_000)
      #expect(size / part < 10_000 && part % mega == 0)
    }
  }

  @Test func asksForWhatIsMissing() {
    #expect(CloudAccount(provider: .s3, name: "", values: [.keyID: "a", .secretKey: "b", .region: " "]).missingField == .region)
    #expect(CloudAccount(provider: .sftp, name: "", values: [.host: "h", .username: "u"]).missingField == .password)
    #expect(CloudAccount(provider: .sftp, name: "", values: [.host: "h", .username: "u", .privateKey: "k"]).missingField == nil)
  }
}

/// What a player of a playlist asks for (`PlaylistReader`), and what any other app on this device could send instead.
@Suite("Playlists for players")
struct PlaylistReaderTests {
  /// A playlist and one part next to it, as a paired server gives them.
  private struct Source: PlaylistSource {
    static let playlist = Data("#EXTM3U\n#EXT-X-TARGETDURATION:4\n#EXTINF:4,\npart0.ts\n#EXT-X-ENDLIST\n".utf8)
    static let part = Data((0..<3_000).map { UInt8(truncatingIfNeeded: $0) })

    func read(part name: String?, offset: Int64, length: Int) async throws -> PlaylistPiece {
      let file: Data
      switch name {
      case nil: file = Self.playlist
      case "part0.ts"?: file = Self.part
      default: throw CloudError.notFound(name ?? "")
      }
      let start = Int(min(max(offset, 0), Int64(file.count)))
      return PlaylistPiece(data: Data(file[start..<min(start + length, file.count)]), size: Int64(file.count))
    }
  }

  /// The head of what's sent for one request, the bytes after it, and whether the connection may go on.
  private static func ask(_ target: String, _ lines: [String] = [], method: String = "GET") async -> (goesOn: Bool, head: String, body: Data) {
    let reader = PlaylistReader(name: "index.m3u8", source: Source())
    var sent = Data()
    let goesOn = await reader.answer(method, ["\(method) \(target) HTTP/1.1"] + lines, target: Substring(target)) { data in
      sent += data
      return true
    }
    let end = sent.range(of: Data("\r\n\r\n".utf8))
    let head = String(decoding: sent[..<(end?.lowerBound ?? sent.endIndex)], as: UTF8.self)
    return (goesOn, head, end.map { Data(sent[$0.upperBound...]) } ?? Data())
  }

  @Test func answersThePlaylistAndRangesOfItsParts() async {
    let list = await Self.ask("/key/index.m3u8?start=1")
    #expect(list.goesOn && list.head.hasPrefix("HTTP/1.1 200 OK") && list.body == Source.playlist)
    let part = await Self.ask("/key/part0.ts", ["Range: bytes=65-74"])
    #expect(part.goesOn && part.head.hasPrefix("HTTP/1.1 206 ") && part.head.contains("Content-Range: bytes 65-74/3000") && part.body == Source.part[65..<75])
    let tail = await Self.ask("/key/part0.ts", ["range: bytes=-100"])
    #expect(tail.head.contains("Content-Range: bytes 2900-2999/3000") && tail.body == Source.part.suffix(100))
    let head = await Self.ask("/key/part0.ts", method: "HEAD")
    #expect(head.goesOn && head.head.hasPrefix("HTTP/1.1 200 OK") && head.head.contains("Content-Length: 3000") && head.body.isEmpty)
  }

  /// Only the playlist and plain names next to it are answered. Ranges that make no sense get no bytes, and numbers too large
  /// for any file are no numbers at all.
  @Test func answersNothingElse() async {
    for target in ["/key/../index.m3u8", "/key/", "/key", "/key/a/part0.ts", "/key/part%2F..%2Fsecret", "/key/%ZZ", "/key/.."] {
      let asked = await Self.ask(target)
      #expect(!asked.goesOn && asked.head.hasPrefix("HTTP/1.1 404 "), "\(target)")
    }
    // A part that isn't there, or not yet: the player asks again later.
    #expect(await Self.ask("/key/part1.ts").head.hasPrefix("HTTP/1.1 503 "))
    for range in ["Range: bytes=3000-", "Range: bytes=20-10"] { #expect(await Self.ask("/key/part0.ts", [range]).head.hasPrefix("HTTP/1.1 416 "), "\(range)") }
    let huge = await Self.ask("/key/part0.ts", ["Range: bytes=-99999999999999999999999"])
    #expect(huge.goesOn && huge.head.contains("Content-Range: bytes 0-2999/3000") && huge.body == Source.part)
  }
}
