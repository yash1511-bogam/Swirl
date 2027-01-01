import Foundation
import Synchronization
import Testing
@testable import CloudStorage

/// How many parts go to a service at once: more while that makes it faster, fewer when it's busy, never more than it takes.
@Suite("Parts at the pace of the service")
struct PaceTests {
  /// Seconds that only go on when the test says.
  final class Clock: Sendable {
    private let seconds = Mutex(0.0)
    var now: Double { seconds.withLock { $0 } }
    func advance(_ by: Double) { seconds.withLock { $0 += by } }
  }

  /// One round: as many parts as may go, which all arrive after `seconds`.
  private static func round(_ pace: PartPace, _ clock: Clock, seconds: (Int) -> Double, bytes: Int64 = 8 << 20) async throws {
    let count = pace.allowed
    for _ in 0..<count { try await pace.take() }
    clock.advance(seconds(count))
    for _ in 0..<count { pace.arrived(bytes) }
  }

  @Test func growsWhileMoreGoesFasterUpToTheMost() async throws {
    let clock = Clock(), pace = PartPace(start: 2, most: 6, clock: { clock.now })
    // A long way to the service: each part takes a second however many go at once, so more at once take more per second.
    for _ in 0..<10 { try await Self.round(pace, clock) { _ in 1 } }
    #expect(pace.allowed == 6 && pace.running == 0)
  }

  @Test func staysWhenMoreDoesntHelp() async throws {
    let clock = Clock(), pace = PartPace(start: 2, most: 8, clock: { clock.now })
    // The line is full: twice as many take twice as long.
    for _ in 0..<10 { try await Self.round(pace, clock) { Double($0) } }
    #expect(pace.allowed == 3)
  }

  @Test func goesBackWhenMoreMadeItSlower() async throws {
    let clock = Clock(), pace = PartPace(start: 2, most: 8, clock: { clock.now })
    try await Self.round(pace, clock) { _ in 1 }
    #expect(pace.allowed == 3)
    // Three at once crowd each other out.
    try await Self.round(pace, clock) { _ in 4 }
    #expect(pace.allowed == 2)
    // And it doesn't try again for a while, even if things look better.
    try await Self.round(pace, clock) { _ in 0.5 }
    #expect(pace.allowed == 2)
    clock.advance(PartPace.calm)
    try await Self.round(pace, clock) { _ in 0.5 }
    try await Self.round(pace, clock) { _ in 0.25 }
    #expect(pace.allowed == 3)
  }

  @Test func halvesWhenTheServiceIsBusy() async throws {
    let clock = Clock(), pace = PartPace(start: 2, most: 8, clock: { clock.now })
    for _ in 0..<6 { try await Self.round(pace, clock) { _ in 1 } }
    #expect(pace.allowed == 8)
    pace.busy()
    #expect(pace.allowed == 4)
    // Answers of the same crowd count once.
    pace.busy()
    #expect(pace.allowed == 4)
    clock.advance(PartPace.grouping + 1)
    pace.busy()
    pace.busy()
    #expect(pace.allowed == 2)
    clock.advance(PartPace.grouping + 1)
    pace.busy()
    clock.advance(PartPace.grouping + 1)
    pace.busy()
    #expect(pace.allowed == 1)
    // It waits before it grows again.
    try await Self.round(pace, clock) { _ in 0.1 }
    try await Self.round(pace, clock) { _ in 0.05 }
    #expect(pace.allowed == 1)
    clock.advance(PartPace.calm)
    try await Self.round(pace, clock) { _ in 0.01 }
    try await Self.round(pace, clock) { _ in 0.005 }
    #expect(pace.allowed == 2)
  }

  @Test func freedPlacesGoToThoseThatWait() async throws {
    let pace = PartPace(start: 1, most: 1)
    try await pace.take()
    let waiting = Task { try await pace.take() }
    let cancelled = Task { try await pace.take() }
    cancelled.cancel()
    pace.failed()
    try await waiting.value
    await #expect(throws: CancellationError.self) { try await cancelled.value }
    #expect(pace.running == 1)
    pace.arrived(1)
    #expect(pace.running == 0)
  }

  @Test func servicesTakeSeveralFilesAtOnceAsTheyCan() {
    let keys: [CloudField: String] = [.keyID: "key", .secretKey: "good"]
    #expect(S3Drive(CloudAccount(provider: .s3, name: "", values: keys), bucket: "b", endpoint: EndpointFinder(host: "s3.pace.test", region: "auto")).filesAtOnce == 3)
    #expect(SFTPDrive(CloudAccount(provider: .sftp, name: "")).filesAtOnce == 2)
    #expect(S3Drive(CloudAccount(provider: .s3, name: "", values: keys), bucket: "b", endpoint: EndpointFinder(host: "s3.pace.test", region: "auto")).pace.most == 8)
  }

  /// A service that says "slow down" makes fewer parts go at once, and the file still arrives whole.
  @Test func busyServiceGetsFewerParts() async throws {
    let service = StreamingS3()
    SimulatedServices.add(service, at: "s3.pace.test")
    let drive = S3Drive(
      CloudAccount(provider: .s3, name: "", values: [.keyID: "key", .secretKey: "good"]), bucket: "films", endpoint: EndpointFinder(host: "s3.pace.test", region: "auto"),
      partSize: 5 << 20)
    let data = Data((0..<(30 << 20)).map { UInt8(truncatingIfNeeded: $0 &* 31 &+ $0 >> 9) })
    service.busy(2)
    let writer = try await drive.write(to: "busy.bin", size: Int64(data.count), resuming: nil) { _ in }
    for start in stride(from: 0, to: data.count, by: 1 << 20) { try await writer.write(data[start..<start + (1 << 20)]) }
    try await writer.finish()
    #expect(drive.pace.allowed == 1)
    #expect(service.file("busy.bin")?.sha256 == digestSHA256(data))
    #expect(await writer.receipt?.verification == .checked)
  }
}
