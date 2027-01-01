import CryptoKit
import Foundation
import Synchronization
import Testing
@testable import CloudStorage

/// A converted video of 3 GB, whose size isn't known until it's done, arrives whole at every kind of service that takes files
/// in parts: S3 and Azure, while it's made.
/// It's made on the way, like FFmpeg's output, and never held: what's counted in memory stays far below its size.
@Suite("Converted videos of any size", .serialized, .timeLimit(.minutes(30)))
struct LargeVideoTests {
  enum Kind: String, CaseIterable, Sendable { case s3, azure }

  private static let s3 = StreamingS3()
  private static let azure = StreamingAzure()
  private static let ready: Void = {
    SimulatedServices.add(s3, at: "s3.video.test")
    SimulatedServices.add(azure, at: "azure.video.test")
  }()

  static func drive(_ kind: Kind) -> any CloudDrive {
    _ = ready
    switch kind {
    case .s3:
      return S3Drive(
        CloudAccount(provider: .s3, name: "", values: [.keyID: "key", .secretKey: "good"]), bucket: "films", endpoint: EndpointFinder(host: "s3.video.test", region: "auto"))
    case .azure:
      return AzureDrive(
        CloudAccount(provider: .azure, name: "", values: [.accountName: "films", .secretKey: StreamingAzure.key, .bucket: "container"]), endpoint: "https://azure.video.test")
    }
  }

  private static func kept(_ kind: Kind, _ name: String) -> KeptFile? {
    switch kind {
    case .s3: s3.file(name)
    case .azure: azure.file(name)
    }
  }

  @Test(arguments: Kind.allCases) func threeGigabytesArrive(_ kind: Kind) async throws {
    let video = Video(size: 3 << 30), memory = TestMemory(most: 256 << 20), drive = Self.drive(kind)
    let writer = try await CloudMemoryScope.$current.withValue(memory) { try await drive.write(to: "video.mp4", size: nil, resuming: nil) { _ in } }
    var hash = SHA256()
    var offset: Int64 = 0
    while offset < video.size {
      let chunk = video.chunk(at: offset)
      hash.update(data: chunk)
      try await writer.write(chunk)
      offset += Int64(chunk.count)
    }
    try await writer.finish()
    let receipt = try #require(await writer.receipt)
    #expect(receipt.size == video.size && receipt.verification == .checked)
    let kept = try #require(Self.kept(kind, CloudPath.name(receipt.path)))
    #expect(kept.size == video.size && kept.sha256 == Data(hash.finalize()))
    // Never more than a few parts at once, nowhere near the whole video, and nothing afterwards.
    #expect(memory.peak <= 256 << 20 && memory.held == 0)
    await drive.close()
  }
}

/// A video as FFmpeg writes it, a quarter of a megabyte at a time: the same megabyte of noise over and over, each step marked
/// with its own number, so that no two are the same and a part in the wrong place is noticed.
struct Video: Sendable {
  static let step = 262_144
  let size: Int64
  private let noise: Data

  init(size: Int64) {
    self.size = size
    var generator = SystemRandomNumberGenerator()
    noise = Data((0..<(1 << 20) + Self.step).map { _ in UInt8.random(in: 0...255, using: &generator) })
  }

  func chunk(at offset: Int64) -> Data {
    let start = Int(offset % Int64(1 << 20)), count = Int(min(Int64(Self.step), size - offset))
    var chunk = Data(noise[noise.startIndex + start..<noise.startIndex + start + count])
    withUnsafeBytes(of: (offset / Int64(Self.step)).bigEndian) { number in
      for index in 0..<min(8, chunk.count) { chunk[chunk.startIndex + index] ^= number[index] }
    }
    return chunk
  }
}
