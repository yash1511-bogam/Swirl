import Foundation
import Testing

@testable import TorrentEngine

@Suite("Keeping a device awake", .timeLimit(.minutes(1)))
struct KeepAwakeTests {
  private let moving = WorkState(moving: [.download])
  private let seeding = WorkState(isSeeding: true)
  private let idle = WorkState()
  private let mains = PowerState.mains
  /// Plugged in, however empty the battery is.
  private let charging = PowerState(hasBattery: true, isOnBattery: false, batteryLevel: 5)

  private func battery(_ level: Int?) -> PowerState { PowerState(hasBattery: true, isOnBattery: true, batteryLevel: level) }

  @Test func onlyWhileDataMovesAsStandard() {
    let choice = KeepAwake.whileTransferring
    #expect(choice.holds(moving, power: mains, batteryLevel: 20))
    #expect(choice.holds(WorkState(moving: [.cloud], isSeeding: true), power: mains, batteryLevel: 20))
    #expect(!choice.holds(seeding, power: mains, batteryLevel: 20))
    #expect(!choice.holds(idle, power: mains, batteryLevel: 20))
  }

  @Test func everyKindOfWorkCounts() {
    for kind in WorkState.Kind.allCases {
      #expect(KeepAwake.whileTransferring.holds(WorkState(moving: [kind]), power: mains, batteryLevel: 20))
    }
  }

  @Test func alsoWhileSeeding() {
    let choice = KeepAwake.alsoWhileSeeding
    #expect(choice.holds(seeding, power: mains, batteryLevel: 20))
    #expect(choice.holds(moving, power: mains, batteryLevel: 20))
    #expect(!choice.holds(idle, power: mains, batteryLevel: 20))
    // The battery matters for seeding, too.
    #expect(!choice.holds(seeding, power: battery(15), batteryLevel: 20))
  }

  @Test func neverMeansNever() {
    let everything = WorkState(moving: Set(WorkState.Kind.allCases), isSeeding: true)
    for work in [moving, seeding, everything] {
      for power in [mains, charging, battery(100)] {
        #expect(!KeepAwake.never.holds(work, power: power, batteryLevel: 0))
      }
    }
  }

  @Test func onBatteryOnlyAboveTheLevel() {
    let choice = KeepAwake.whileTransferring
    #expect(choice.holds(moving, power: battery(21), batteryLevel: 20))
    #expect(!choice.holds(moving, power: battery(20), batteryLevel: 20))
    #expect(!choice.holds(moving, power: battery(3), batteryLevel: 20))
    #expect(choice.holds(moving, power: charging, batteryLevel: 20))
  }

  @Test func theEndsOfTheScale() {
    let choice = KeepAwake.whileTransferring
    #expect(choice.holds(moving, power: battery(1), batteryLevel: 0))
    #expect(!choice.holds(moving, power: battery(0), batteryLevel: 0))
    #expect(!choice.holds(moving, power: battery(100), batteryLevel: 100))
    #expect(choice.holds(moving, power: mains, batteryLevel: 100))
  }

  @Test func aBatteryThatDoesntSayHowFullItIs() {
    #expect(!KeepAwake.whileTransferring.holds(moving, power: battery(nil), batteryLevel: 20))
    #expect(KeepAwake.whileTransferring.holds(moving, power: battery(nil), batteryLevel: 0))
  }

  @Test func levelsStayWithinTheScale() {
    #expect(battery(140).batteryLevel == 100)
    #expect(battery(-3).batteryLevel == 0)
    #expect(battery(nil).batteryLevel == nil)
  }

  @Test func savedChoicesKeepTheirNames() {
    // Settings of earlier versions and of the other devices are read by these, and Android's bridge sends the kinds.
    #expect(KeepAwake.allCases.map(\.rawValue) == ["transferring", "seeding", "never"])
    #expect(WorkState.Kind.allCases.map(\.rawValue) == ["download", "upload", "check", "media", "cloud", "web", "sync", "unpack", "move", "batch"])
    #expect(KeepAwake.batteryLevels.contains(KeepAwake.standardBatteryLevel))
    #expect(KeepAwake.batteryLevels == KeepAwake.batteryLevels.sorted())
  }

  @Test func whenDoneWaitsForEveryKindOfWorkButSeeding() {
    // A sync, an unpacking, a move and a batch as much as a download: while it moves the device stays awake, and while it
    // only waits it doesn't, and in both cases it isn't done.
    for kind in WorkState.Kind.allCases where kind != .upload {
      #expect(!WorkState(moving: [kind]).isDone)
      #expect(KeepAwake.whileTransferring.holds(WorkState(moving: [kind]), power: mains, batteryLevel: 20))
      #expect(!WorkState(waiting: [kind]).isDone)
      #expect(!KeepAwake.whileTransferring.holds(WorkState(waiting: [kind]), power: mains, batteryLevel: 20))
    }
    // Giving to others never ends by itself.
    #expect(WorkState(moving: [.upload], isSeeding: true).isDone)
    #expect(seeding.isDone)
    #expect(idle.isDone)
  }

  @Test func theAppsPartsAddUp() {
    var work = WorkState(isSeeding: true)
    work.add(.sync, moving: true)
    work.add(.cloud, moving: false, waiting: true)
    work.add(.media, moving: false)
    #expect(work == WorkState(moving: [.sync], waiting: [.cloud], isSeeding: true))
    #expect(!work.isDone)
    #expect(KeepAwake.whileTransferring.holds(work, power: mains, batteryLevel: 20))
  }

  @Test func anOddLevelShowsAsTheNearestChoice() {
    #expect(KeepAwake.batteryLevel(near: 20) == 20)
    #expect(KeepAwake.batteryLevel(near: 23) == 20)
    #expect(KeepAwake.batteryLevel(near: 80) == 100)
    #expect(KeepAwake.batteryLevel(near: -40) == 0)
    #expect(KeepAwake.batteryLevel(near: 1_000) == 100)
  }
}

@Suite("Waking up", .serialized, .timeLimit(.minutes(1)))
struct WakeTests {
  private let workspace = LoopbackTransferTests.Workspace()

  @Test func aSessionThatHasNotStartedStaysAsItIs() async {
    defer { workspace.cleanup() }
    let session = workspace.session("woken", directory: workspace.leechDirectory, encryption: .prefer)
    await session.deviceWoke()
    #expect(await session.listeningPort == 0)
  }

  @Test func aRunningSessionGoesOnWhereItWas() async throws {
    defer { workspace.cleanup() }
    let session = workspace.session("woken", directory: workspace.leechDirectory, encryption: .prefer)
    defer { Task { await session.shutdown() } }
    await session.start()
    let port = await session.listeningPort
    try #require(port != 0)
    await session.deviceWoke()
    #expect(await session.listeningPort == port)
    let network = await session.network
    #expect(network.isListening)
    await session.shutdown()
  }

  @Test func nothingOpensAgainAfterQuitting() async {
    defer { workspace.cleanup() }
    let session = workspace.session("woken", directory: workspace.leechDirectory, encryption: .prefer)
    await session.start()
    await session.shutdown()
    await session.deviceWoke()
    let network = await session.network
    #expect(!network.isListening)
  }
}
