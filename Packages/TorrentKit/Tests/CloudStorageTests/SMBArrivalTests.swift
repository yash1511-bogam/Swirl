import CryptoKit
import Foundation
import Testing
@testable import CloudStorage

/// What arrives on a shared folder is what was sent, against `SimulatedSMB` damaging files on purpose. SMB states no
/// checksum of its own, so the size is compared before a file gets its name, and everything else is found by reading the file
/// back, which the apps offer for every file that says "Size matches". A damaged file is never "Checked".
@Suite("SMB files arrive whole", .serialized, .timeLimit(.minutes(2)))
struct SMBArrivalTests {
  enum Damage: String, CaseIterable, Sendable { case changesByte, losesPart, cutsFile }

  /// Three blocks or more in every dialect, and not a multiple of one.
  private static let size = 3_000_123

  private static func data(_ count: Int) -> Data { Data((0..<count).map { UInt8(truncatingIfNeeded: $0 &* 31 &+ $0 >> 11) }) }

  private static func damage(_ server: SimulatedSMB, _ damage: Damage) {
    server.faults.withLock { faults in
      faults.changesByte = damage == .changesByte
      // In the middle, so that the blocks after it still make the file as large as it should be.
      faults.losesWriteAt = damage == .losesPart ? size / 2 : nil
      faults.cutsFile = damage == .cutsFile
    }
  }

  private static func stored(_ server: SimulatedSMB, _ path: String) -> Data? {
    server.files.withLock { $0[SimulatedSMB.key(path.replacingOccurrences(of: "/", with: "\\"))]?.data }
  }

  /// Without damage, the size matches, and reading back agrees with what was sent.
  @Test(arguments: [false, true]) func readsBackWhatArrivedWhole(isEncrypted: Bool) async throws {
    var options = SimulatedSMB.Options()
    if !isEncrypted { options.cipher = nil }
    let server = SimulatedSMB(options), drive = SMBTests.drive(server), data = Self.data(Self.size)
    let writer = try await drive.write(to: "whole/film.bin", size: Int64(data.count), resuming: nil) { _ in }
    try await writer.write(data)
    try await writer.finish()
    let receipt = try #require(await writer.receipt)
    #expect(receipt.path == "whole/film.bin" && receipt.size == Int64(data.count) && receipt.verification == .sizeMatches)
    let sha256 = try #require(receipt.sha256)
    #expect(sha256 == Data(SHA256.hash(data: data)))
    #expect(try await drive.readBack(receipt.path, size: receipt.size, sha256: sha256))
    #expect(Self.stored(server, "whole/film.bin") == data)
    await drive.close()
  }

  /// A server that changes a byte or loses a block keeps a file as large as what was sent: it gets its name and says that
  /// only its size was compared, and reading it back finds the difference. One that loses the end of the file is noticed
  /// by its size before it gets a name, and nothing of it stays.
  @Test(arguments: Damage.allCases) func noticesWhatIsntWhatWasSent(_ damage: Damage) async throws {
    let server = SimulatedSMB(), drive = SMBTests.drive(server), data = Self.data(Self.size), path = "damaged/\(damage).bin"
    let sent = Data(SHA256.hash(data: data))
    Self.damage(server, damage)
    let writer = try await drive.write(to: path, size: Int64(data.count), resuming: nil) { _ in }
    switch damage {
    case .cutsFile:
      await #expect(throws: CloudError.damaged("\(damage).bin")) {
        try await writer.write(data)
        try await writer.finish()
      }
      await writer.cancel()
      #expect(await writer.receipt == nil)
      #expect(try await drive.list("damaged").isEmpty)
    case .changesByte, .losesPart:
      try await writer.write(data)
      try await writer.finish()
      let receipt = try #require(await writer.receipt)
      #expect(receipt.verification == .sizeMatches)
      #expect(receipt.sha256 == sent)
      let kept = try #require(Self.stored(server, path))
      #expect(kept.count == data.count && kept != data)
      #expect(try await drive.list("damaged").first?.size == Int64(data.count))
      #expect(try await !drive.readBack(receipt.path, size: receipt.size, sha256: sent))
    }
    // Each damage happened once, and nothing is left waiting to happen to the next file.
    let left = server.faults.withLock { ($0.changesByte, $0.losesWriteAt, $0.cutsFile) }
    #expect(left.0 == false && left.1 == nil && left.2 == false)
    await drive.close()
  }

  /// A file whose end went missing after an upload, or that was changed since, isn't what was sent either.
  @Test func readingBackComparesSizeAndContent() async throws {
    let server = SimulatedSMB(), drive = SMBTests.drive(server), data = Self.data(300_000)
    let writer = try await drive.write(to: "later/film.bin", size: Int64(data.count), resuming: nil) { _ in }
    try await writer.write(data)
    try await writer.finish()
    let receipt = try #require(await writer.receipt), sha256 = try #require(receipt.sha256)
    func change(_ body: (inout SMBNode?) -> Void) {
      server.files.withLock { files in body(&files[SimulatedSMB.key("later\\film.bin")]) }
    }
    change { $0?.data[150_000] ^= 1 }
    #expect(try await !drive.readBack(receipt.path, size: receipt.size, sha256: sha256))
    change { $0?.data = Data(data.dropLast(1)) }
    #expect(try await !drive.readBack(receipt.path, size: receipt.size, sha256: sha256))
    change { $0?.data = data }
    #expect(try await drive.readBack(receipt.path, size: receipt.size, sha256: sha256))
    change { $0 = nil }
    await #expect(throws: CloudError.notFound("film.bin")) { _ = try await drive.readBack(receipt.path, size: receipt.size, sha256: sha256) }
    await drive.close()
  }
}
