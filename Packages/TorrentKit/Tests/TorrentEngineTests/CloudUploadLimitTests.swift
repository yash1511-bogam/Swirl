import Foundation
import Testing
@testable import TorrentEngine

/// One limit for everything this device sends to the cloud: the apps' own uploads take from the limiter that transfers to
/// the cloud share, in the same steps, so that no amount can hang and everyone who waits gets turns of the same size. Only
/// how long something took at least is checked, which a slow machine can't make shorter.
@Suite("One limit for uploads to the cloud", .timeLimit(.minutes(1)))
struct CloudUploadLimitTests {
  private static func send(_ count: Int, of size: Int, through chain: LimiterChain) async {
    for _ in 0..<count { await chain.acquire(size) }
  }

  @Test func stepsAreTheSameForEveryoneAndFitWhatALimiterHolds() {
    // Without a limit, all at once.
    #expect(LimiterChain.step(5 << 20, lowest: nil) == 5 << 20)
    // A file's megabyte and a block of a piece take turns of the same size from a limit of 10 MB/s.
    #expect(LimiterChain.step(1 << 20, lowest: 10 << 20) == 64 << 10)
    #expect(LimiterChain.step(256 << 10, lowest: 10 << 20) == 64 << 10)
    #expect(LimiterChain.step(10 << 10, lowest: 10 << 20) == 10 << 10)
    // Never more than half of what the lowest limit holds, and never nothing.
    #expect(LimiterChain.step(1 << 20, lowest: 100 << 10) == 50 << 10)
    #expect(LimiterChain.step(1 << 20, lowest: 1) == 1)
  }

  /// Such as a copy of what's saved here, read a megabyte at a time, which a limit below 1 MB/s never held at once before.
  @Test func moreThanALimiterHoldsStillGoes() async {
    let chain = LimiterChain(limiters: [RateLimiter(rate: 4 << 20)])
    let start = ContinuousClock.now
    await chain.acquire(6 << 20)
    // A second's worth was there at once, and the rest took its time.
    #expect(ContinuousClock.now - start >= .milliseconds(400))
  }

  @Test func twoAtOnceShareTheLimitAndBothGetOn() async {
    let chain = LimiterChain(limiters: [RateLimiter(rate: 2 << 20)])
    let start = ContinuousClock.now
    // A file read a megabyte at a time next to a stream of small blocks: neither waits for the other to be done.
    async let large: Void = Self.send(2, of: 1 << 20, through: chain)
    async let small: Void = Self.send(32, of: 32 << 10, through: chain)
    _ = await (large, small)
    // 3 MB at 2 MB/s, of which 2 MB were there at once: together they never went faster than the limit.
    #expect(ContinuousClock.now - start >= .milliseconds(400))
  }

  @Test func whatTheAppsSendTakesFromTheLimitTheTransfersShare() async {
    var configuration = SessionConfiguration(downloadDirectory: URL.temporaryDirectory)
    configuration.cloud.uploadLimit = 16 << 10
    let database = URL.temporaryDirectory.appending(path: "CloudUploadLimitTests-\(UUID().uuidString).sqlite")
    defer { try? FileManager.default.removeItem(at: database) }
    let session = TorrentSession(configuration: configuration, databaseURL: database)
    // A second's worth goes at once, and then the limit holds whoever sends next.
    let start = ContinuousClock.now
    await session.takeCloudUpload(16 << 10)
    await session.takeCloudUpload(8 << 10)
    #expect(ContinuousClock.now - start >= .milliseconds(400))
  }
}
