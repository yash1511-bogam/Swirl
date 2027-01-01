import Foundation
import Testing
@testable import TorrentEngine

/// What the system has left is read again from time to time, and the budget follows it in the steps of a warning
/// without taking back what's counted. The readings here are made up, so nothing depends on the computer the tests
/// run on, and time only matters where the limit grows back, which is waited for within bounds.
@Suite("Memory readings", .serialized, .timeLimit(.minutes(2)))
struct MemoryReadingTests {
  static let mb = 1 << 20

  @Test func aReadingLowersTheLimitInStepsAndTakesNothingBack() throws {
    let budget = MemoryBudget(limit: 96 * Self.mb, recoveryPause: .seconds(3600))
    let heard = Locked<[MemoryBudget.Pressure]>([])
    budget.onPressure { level in heard.withLock { $0.append(level) } }
    #expect(budget.open("a", guaranteed: 32 * Self.mb))
    let kept = try #require(budget.takeNow(60 * Self.mb, for: "a", as: .pieces))
    // A quarter of what's left, with what's counted here added back, still holds all of it.
    budget.noteFree(324 * Self.mb)
    #expect(budget.limit == 96 * Self.mb && !budget.isLowOnFreeMemory && budget.usage.free == 324 * Self.mb)
    // A little less, and half of it may be used: what's counted stays, but nothing more is given out.
    budget.noteFree(300 * Self.mb)
    #expect(budget.limit == 48 * Self.mb && budget.isLowOnFreeMemory)
    #expect(budget.reserved == 60 * Self.mb && kept.bytes == 60 * Self.mb)
    #expect(budget.takeNow(Self.mb, for: "a", as: .pieces) == nil)
    // Much less, and a quarter.
    budget.noteFree(100 * Self.mb)
    #expect(budget.limit == 24 * Self.mb)
    // Plenty again: it doesn't jump back, but grows back slowly.
    budget.noteFree(4 << 30)
    #expect(budget.limit == 24 * Self.mb && !budget.isLowOnFreeMemory)
    // Readings aren't warnings: nobody was asked to let go of anything.
    #expect(budget.pressure == .normal && heard.withLock { $0 }.isEmpty)
    kept.release()
    #expect(budget.reserved == 0)
  }

  @Test func readingsNearAStepDontMoveItBackAndForth() {
    let ceiling = 96 * Self.mb
    func step(_ free: Int, from before: MemoryBudget.Pressure) -> MemoryBudget.Pressure {
      MemoryBudget.step(free: free * Self.mb, reserved: 0, ceiling: ceiling, before: before)
    }
    #expect(step(384, from: .normal) == .normal)
    #expect(step(380, from: .normal) == .warning)
    // Back to all of it only with an eighth to spare.
    #expect(step(400, from: .warning) == .warning)
    #expect(step(432, from: .warning) == .normal)
    #expect(step(190, from: .warning) == .critical)
    #expect(step(200, from: .critical) == .critical)
    #expect(step(240, from: .critical) == .warning)
    // What's counted here is part of what the system no longer has, so the budget doesn't shrink for its own use.
    #expect(MemoryBudget.step(free: 300 * Self.mb, reserved: 96 * Self.mb, ceiling: ceiling, before: .normal) == .normal)
    // Nonsense says nothing good.
    #expect(MemoryBudget.step(free: -1, reserved: 0, ceiling: ceiling, before: .normal) == .critical)
  }

  @Test func aBetterReadingGrowsTheLimitBackSlowly() async throws {
    let budget = MemoryBudget(limit: 100 * Self.mb, recoveryPause: .milliseconds(20))
    budget.noteFree(10 * Self.mb)
    #expect(budget.limit == 25 * Self.mb)
    budget.noteFree(4 << 30)
    for _ in 0..<500 where budget.limit < 100 * Self.mb { try await Task.sleep(for: .milliseconds(10)) }
    #expect(budget.limit == 100 * Self.mb)
    // A warning that comes meanwhile still counts more than a calm reading.
    budget.setPressure(.critical)
    budget.noteFree(4 << 30)
    #expect(budget.limit == 25 * Self.mb && budget.pressure == .critical)
    budget.setPressure(.normal)
  }

  @Test func aReadingFromATaskThatWasCancelledComesTooLate() async {
    let budget = MemoryBudget(limit: 64 * Self.mb, recoveryPause: .seconds(3600))
    let late = Task {
      try? await Task.sleep(for: .seconds(3600))
      budget.noteFree(Self.mb)
    }
    late.cancel()
    await late.value
    #expect(budget.limit == 64 * Self.mb && budget.usage.free == nil)
  }

  @Test func withoutReadingsItGrowsBack() async throws {
    let budget = MemoryBudget(limit: 64 * Self.mb, recoveryPause: .milliseconds(10))
    budget.noteFree(Self.mb)
    #expect(budget.limit == 16 * Self.mb)
    budget.stopReading()
    for _ in 0..<500 where budget.limit < 64 * Self.mb { try await Task.sleep(for: .milliseconds(10)) }
    #expect(budget.limit == 64 * Self.mb && budget.usage.free == nil)
  }

  /// Every kind of device starts with all of its ceiling: what the system has left is a reading like the later ones.
  @Test func eachKindOfDeviceStartsWithAllOfItsCeiling() {
    #expect(MemorySettings(deviceClass: .phone).ceiling == 96 * Self.mb)
    #expect(MemorySettings(deviceClass: .tablet).ceiling == 192 * Self.mb)
    #expect(MemorySettings(deviceClass: .desktop, limit: 10 * Self.mb).ceiling == 10 * Self.mb)
    #expect(MemorySettings(deviceClass: .phone).readsFreeMemory)
    #expect(!MemorySettings(deviceClass: .phone, followsSystem: false).readsFreeMemory)
    #expect(!MemorySettings(limit: 64 * Self.mb).readsFreeMemory)
  }

  /// The session reads what the system has left when it starts and when the app comes to the front, where the system says,
  /// and not at all when its settings give a limit or don't follow the system.
  @Test(arguments: [false, true]) func theSessionReadsWhereTheSystemSays(followsSystem: Bool) async throws {
    let workspace = LoopbackTransferTests.Workspace()
    try FileManager.default.createDirectory(at: workspace.leechDirectory, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: workspace.root) }
    var configuration = SessionConfiguration(downloadDirectory: workspace.leechDirectory)
    configuration.listenPort = UInt16.random(in: 40000...60000)
    configuration.dhtEnabled = false
    configuration.lpdEnabled = false
    configuration.memory = MemorySettings(deviceClass: .phone, followsSystem: followsSystem)
    let session = TorrentSession(configuration: configuration, databaseURL: workspace.root.appending(path: "reading.sqlite"))
    #expect(session.memoryBudget.ceiling == 96 * Self.mb)
    await session.start()
    await session.appCameToFront()
    let reads = followsSystem && MemoryBudget.freeMemory() != nil
    #expect((await session.memoryUsage().free != nil) == reads)
    // A limit of the settings' own ends the readings, and what may be used grows back to it.
    configuration.memory = MemorySettings(deviceClass: .phone, limit: 40 * Self.mb, followsSystem: followsSystem)
    await session.updateConfiguration(configuration)
    await session.appCameToFront()
    #expect(await session.memoryUsage().free == nil)
    #expect(session.memoryBudget.ceiling == 40 * Self.mb)
    await session.shutdown()
  }
}
