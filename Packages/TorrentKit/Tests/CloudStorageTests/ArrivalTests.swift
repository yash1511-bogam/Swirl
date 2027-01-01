import CryptoKit
import Foundation
import Synchronization
import Testing
@testable import CloudStorage

/// Every kind of service, some of them faulty on purpose: what arrived is compared with what was sent, nothing that's
/// there is ever replaced, and the memory that uploads keep is counted and given back. The web services are simulated,
/// and SFTP goes to the server program that comes with macOS, with something in between that can change what goes past.
@Suite("Files arrive whole", .serialized, .timeLimit(.minutes(5)))
struct ArrivalTests {
  enum Kind: String, CaseIterable, Sendable { case s3, backblaze, r2, gcs, azure, sftp, webdav }

  private static let root = FileManager.default.temporaryDirectory.appending(path: "arrival-\(UUID().uuidString)")
  private static let s3 = SimulatedS3(host: "s3.arrival.test")
  private static let backblaze = SimulatedS3(host: "b2.arrival.test", keepsVersions: true, refusesChecksums: true, refusesConditions: true)
  private static let r2 = SimulatedS3(host: "r2.arrival.test", style: .cloudflare)
  private static let gcs = SimulatedS3(host: "gcs.arrival.test", style: .google)
  /// Like Amazon in a region that doesn't have what it added later.
  private static let older = SimulatedS3(host: "old.arrival.test", refusesChecksums: true, refusesConditions: true)
  private static let azure = SimulatedAzure()
  /// Nextcloud, which says the checksum of each part and of the whole file.
  private static let webdav = SimulatedWebDAV(host: "webdav.arrival.test", style: .nextcloud)
  /// What happens to SFTP's messages on their way to the server.
  private static let sftp = Faults()
  private static let ready: Void = {
    let services: [(any SimulatedServices.Service, String)] = [
      (s3, "s3.arrival.test"), (backblaze, "b2.arrival.test"), (r2, "r2.arrival.test"), (gcs, "gcs.arrival.test"), (older, "old.arrival.test"),
      (azure, "azure.arrival.test"), (webdav, "webdav.arrival.test"),
    ]
    for (service, host) in services { SimulatedServices.add(service, at: host) }
    try? FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
  }()

  /// Large enough to go in at least three parts everywhere, and small enough to go at once everywhere.
  private static let inParts = 24_000_000
  private static let atOnce = 300_000
  private static let partSize = 5 * 1_048_576
  /// As many parts on their way as S3's pace ever allows, and one being filled.
  private static let mostKept = 9 * partSize

  private static func drive(_ kind: Kind, offersChecksums: Bool = true) -> any CloudDrive {
    _ = ready
    let keys: [CloudField: String] = [.keyID: "key", .secretKey: "good"]
    func s3(_ provider: CloudProvider, _ host: String) -> S3Drive {
      S3Drive(
        CloudAccount(provider: provider, name: "", values: keys), bucket: "films", endpoint: EndpointFinder(host: host, region: "auto"), partSize: Int64(partSize))
    }
    switch kind {
    case .s3: return s3(.s3, "s3.arrival.test")
    case .backblaze: return s3(.backblaze, "b2.arrival.test")
    case .r2: return s3(.r2, "r2.arrival.test")
    case .gcs: return s3(.gcs, "gcs.arrival.test")
    case .azure:
      return AzureDrive(
        CloudAccount(provider: .azure, name: "", values: [.accountName: "films", .secretKey: SimulatedAzure.key, .bucket: "container"]),
        endpoint: "https://azure.arrival.test", partSize: Int64(partSize))
    case .webdav:
      return WebDAVDrive(
        CloudAccount(provider: .webdav, name: "", values: [.host: "webdav.arrival.test", .username: SimulatedWebDAV.user, .password: SimulatedWebDAV.password]),
        partSize: Int64(partSize))
    case .sftp:
      return SFTPDrive(CloudAccount(provider: .sftp, name: "")) { _ in
        Meddler(try SSHSession.direct(URL(filePath: "/usr/libexec/sftp-server"), ["-d", root.path]), faults: sftp, offersChecksums: offersChecksums)
      }
    }
  }

  private static func faults(_ kind: Kind) -> Faults {
    switch kind {
    case .s3: s3.faults
    case .backblaze: backblaze.faults
    case .r2: r2.faults
    case .gcs: gcs.faults
    case .azure: azure.faults
    case .sftp: sftp
    case .webdav: webdav.faults
    }
  }

  /// Saves a file the way someone else would, without Swirl.
  private static func put(_ kind: Kind, _ path: String, _ data: Data) throws {
    switch kind {
    case .s3: s3.put(path, data)
    case .backblaze: backblaze.put(path, data)
    case .r2: r2.put(path, data)
    case .gcs: gcs.put(path, data)
    case .azure: azure.put(path, data)
    case .sftp: try data.write(to: root.appending(path: path))
    case .webdav: webdav.put(path, data)
    }
  }

  private static func random(_ count: Int) -> Data {
    var generator = SystemRandomNumberGenerator()
    var data = Data(capacity: count + 8)
    while data.count < count { Swift.withUnsafeBytes(of: generator.next()) { data.append(contentsOf: $0) } }
    return data.prefix(count)
  }

  /// The file that's there now, or nil if there's none.
  private static func download(_ drive: any CloudDrive, _ path: String) async throws -> Data? {
    guard let item = try await drive.list(CloudPath.parent(path)).first(where: { $0.path == path && !$0.isFolder }) else { return nil }
    var data = Data()
    while let size = item.size, Int64(data.count) < size {
      let part = try await drive.read(item, range: Int64(data.count)..<min(Int64(data.count) + 3_000_000, size))
      guard !part.isEmpty else { break }
      data += part
    }
    return data
  }

  private static func clean(_ drive: any CloudDrive) async throws {
    for item in try await drive.list("") { try await drive.delete(item) }
    await drive.close()
  }

  /// With nothing wrong, every service states enough to be sure of a file, in one go and in parts.
  @Test(arguments: Kind.allCases) func checksWhatArrived(_ kind: Kind) async throws {
    let drive = Self.drive(kind)
    for size in [0, Self.atOnce, Self.inParts] {
      let data = Self.random(size), path = "whole/\(size).bin"
      let writer = try await drive.write(to: path, size: Int64(size), resuming: nil) { _ in }
      try await writer.write(data)
      try await writer.finish()
      let receipt = try #require(await writer.receipt)
      #expect(receipt.path == path && receipt.size == Int64(size))
      // Worked out for files that go in one go, and where a service may state nothing of its own.
      if size < Self.partSize || kind == .sftp { #expect(receipt.sha256 == digestSHA256(data)) }
      #expect(receipt.verification == .checked, "\(kind) \(size)")
      #expect(try await Self.download(drive, path) == data)
    }
    try await Self.clean(drive)
  }

  /// A service that changes a byte, loses a part or cuts a file is noticed, every time and wherever it happens. What it
  /// has is removed, and so is everything that was on its way.
  @Test(arguments: Kind.allCases, [Faults.Kind.changesByte, .losesPart, .cutsFile])
  func noticesWhatIsntWhatWasSent(_ kind: Kind, _ fault: Faults.Kind) async throws {
    let drive = Self.drive(kind), faults = Self.faults(kind)
    // Parts only get lost from files in parts.
    for size in fault == .losesPart ? [Self.inParts] : [Self.atOnce, Self.inParts] {
      let data = Self.random(size), path = "damaged/\(fault)-\(size).bin"
      // Each time, so that sending a part again doesn't help.
      faults.set(fault, times: 1_000)
      let writer = try await drive.write(to: path, size: Int64(size), resuming: nil) { _ in }
      await #expect(throws: CloudError.damaged(CloudPath.name(path)), "\(kind) \(fault) \(size)") {
        try await writer.write(data)
        try await writer.finish()
      }
      faults.reset()
      await writer.cancel()
      let left = (try? await drive.list("damaged")) ?? []
      #expect(left.isEmpty, "\(kind) \(fault) \(size): \(left.map(\.name))")
      #expect(await writer.receipt == nil)
    }
    if let service = [Kind.s3: Self.s3, .backblaze: Self.backblaze, .r2: Self.r2, .gcs: Self.gcs][kind] { #expect(service.unfinishedUploads == 0) }
    try await Self.clean(drive)
  }

  /// What went wrong once with a part passes when it's sent again: a byte that changed on the way, or an answer that got
  /// lost after the part had arrived.
  @Test(arguments: [
    (Kind.s3, Faults.Kind.changesByte), (.backblaze, .changesByte), (.r2, .changesByte), (.gcs, .changesByte), (.azure, .changesByte),
    (.s3, .losesAnswer), (.azure, .losesAnswer), (.webdav, .changesByte),
  ])
  func sendsAPartAgain(_ kind: Kind, _ fault: Faults.Kind) async throws {
    let drive = Self.drive(kind), data = Self.random(Self.inParts), path = "again/\(fault).bin"
    Self.faults(kind).set(fault, times: 1)
    defer { Self.faults(kind).reset() }
    let writer = try await drive.write(to: path, size: Int64(data.count), resuming: nil) { _ in }
    try await writer.write(data)
    try await writer.finish()
    #expect(await writer.receipt?.verification == .checked)
    #expect(try await Self.download(drive, path) == data)
    try await Self.clean(drive)
  }

  /// Someone else saves a file under the same name while an upload is on its way. Theirs stays. The upload gets another
  /// free name where the service allows that, and otherwise says that the name is taken, so it can start again under another.
  @Test(arguments: Kind.allCases) func neverReplacesWhatAppearsMeanwhile(_ kind: Kind) async throws {
    let drive = Self.drive(kind), theirs = Data("Someone else's".utf8)
    for size in [Self.atOnce, Self.inParts] {
      let data = Self.random(size), path = "race/film \(size).bin"
      let writer = try await drive.write(to: path, size: Int64(size), resuming: nil) { _ in }
      try await writer.write(data)
      try Self.put(kind, path, theirs)
      // Parts that S3 and Azure put together keep the name they were sent with.
      let isRenamed = size == Self.atOnce || [.sftp, .webdav].contains(kind)
      if isRenamed {
        try await writer.finish()
        let receipt = try #require(await writer.receipt)
        #expect(receipt.path == "race/film \(size) 2.bin", "\(kind) \(size)")
        #expect(try await Self.download(drive, receipt.path) == data)
      } else {
        await #expect(throws: CloudError.alreadyExists("film \(size).bin")) { try await writer.finish() }
        await writer.cancel()
      }
      #expect(try await Self.download(drive, path) == theirs, "\(kind) \(size)")
    }
    try await Self.clean(drive)
  }

  /// A service without Amazon's checksums and conditions, which says so only when it's asked for them. The upload goes on
  /// without, and looks before it saves instead.
  @Test func makesDoWithoutWhatAServiceRefuses() async throws {
    _ = Self.ready
    let drive = S3Drive(
      CloudAccount(provider: .s3, name: "", values: [.keyID: "key", .secretKey: "good"]), bucket: "films",
      endpoint: EndpointFinder(host: "old.arrival.test", region: "auto"), partSize: Int64(Self.partSize))
    #expect(drive.currentFlavor.hasChecksums && drive.currentFlavor.hasCondition)
    for size in [Self.atOnce, Self.inParts] {
      let data = Self.random(size), path = "old/\(size).bin"
      let writer = try await drive.write(to: path, size: Int64(size), resuming: nil) { _ in }
      try await writer.write(data)
      try await writer.finish()
      #expect(await writer.receipt?.verification == .checked)
      #expect(try await Self.download(drive, path) == data)
    }
    #expect(!drive.currentFlavor.hasChecksums && !drive.currentFlavor.hasCondition)
    let writer = try await drive.write(to: "old/\(Self.atOnce).bin", size: 4, resuming: nil) { _ in }
    try await writer.write(Data("mine".utf8))
    try await writer.finish()
    #expect(await writer.receipt?.path == "old/\(Self.atOnce) 2.bin")
    try await Self.clean(drive)
  }

  /// A server that states no checksum: the size is compared, and a changed byte is found by reading the file back.
  @Test func comparesByReadingBack() async throws {
    let drive = Self.drive(.sftp, offersChecksums: false), data = Self.random(Self.atOnce)
    for fault in [nil, Faults.Kind.changesByte] {
      Self.sftp.set(fault, times: 1)
      defer { Self.sftp.reset() }
      let path = "back/\(fault == nil ? "same" : "changed").bin"
      let writer = try await drive.write(to: path, size: Int64(data.count), resuming: nil) { _ in }
      try await writer.write(data)
      try await writer.finish()
      let receipt = try #require(await writer.receipt)
      #expect(receipt.verification == .sizeMatches)
      let sha256 = try #require(receipt.sha256)
      #expect(try await drive.readBack(receipt.path, size: receipt.size, sha256: sha256) == (fault == nil))
    }
    // One that's gone, or of another size, isn't what was sent either.
    await #expect(throws: CloudError.notFound("gone.bin")) { _ = try await drive.readBack("back/gone.bin", size: 1, sha256: Data()) }
    #expect(try await drive.readBack("back/same.bin", size: Int64(data.count) + 1, sha256: digestSHA256(data)) == false)
    try await Self.clean(drive)
  }

  // MARK: Memory

  enum Outcome: String, CaseIterable, Sendable { case finished, failed, cancelled }

  /// What a writer keeps is counted while it keeps it, and all of it goes back however the upload ends.
  @Test(arguments: Outcome.allCases) func givesBackAllOfItsMemory(_ outcome: Outcome) async throws {
    let memory = TestMemory(), drive = Self.drive(.s3), data = Self.random(Self.inParts)
    let writer = try await CloudMemoryScope.$current.withValue(memory) {
      try await drive.write(to: "memory/\(outcome).bin", size: Int64(data.count), resuming: nil) { _ in }
    }
    #expect(writer.memoryNeed == Self.partSize)
    switch outcome {
    case .finished:
      try await writer.write(data)
      try await writer.finish()
    case .failed:
      Self.s3.faults.set(.deniesAccess, times: 1_000)
      defer { Self.s3.faults.reset() }
      await #expect(throws: CloudError.accessDenied) {
        try await writer.write(data)
        try await writer.finish()
      }
    case .cancelled:
      try await writer.write(data.prefix(12_000_000))
      #expect(memory.held > 0)
      await writer.cancel()
    }
    #expect(memory.held == 0)
    #expect(memory.peak > 0 && memory.peak <= Self.mostKept)
    await writer.cancel()
    #expect(Self.s3.unfinishedUploads == 0)
    try await Self.clean(drive)
  }

  /// However slowly the service takes the parts, the writer keeps no more than a few: whoever writes waits instead.
  @Test func aSlowServiceDoesntMakeItKeepMore() async throws {
    let memory = TestMemory(), drive = Self.drive(.s3), data = Self.random(60_000_000)
    Self.s3.faults.pace(delay: 0.2)
    defer { Self.s3.faults.reset() }
    let writer = try await CloudMemoryScope.$current.withValue(memory) {
      try await drive.write(to: "memory/slow.bin", size: Int64(data.count), resuming: nil) { _ in }
    }
    for start in stride(from: 0, to: data.count, by: 1_000_000) { try await writer.write(data[start..<min(start + 1_000_000, data.count)]) }
    try await writer.finish()
    #expect(memory.peak <= Self.mostKept && memory.held == 0)
    #expect(try await Self.download(drive, "memory/slow.bin") == data)
    try await Self.clean(drive)
  }

  /// Bytes that were counted by whoever made them, as a torrent's pieces are, go as they are. Nothing more is counted for
  /// them, and their count goes back once the service has them.
  @Test func keepsTheCallersCountUntilThePartsArrived() async throws {
    let caller = TestMemory(), memory = TestMemory(), drive = Self.drive(.s3), data = Self.random(12_000_000), gate = Gate()
    Self.s3.faults.pace(gate: gate)
    defer { Self.s3.faults.reset() }
    let writer = try await CloudMemoryScope.$current.withValue(memory) {
      try await drive.write(to: "memory/given.bin", size: Int64(data.count), resuming: nil) { _ in }
    }
    let hold = try #require(caller.holdNow(2 * Self.partSize))
    try await writer.write(data.prefix(2 * Self.partSize), counted: hold)
    #expect(caller.held == 2 * Self.partSize && memory.held == 0)
    gate.open()
    try await writer.write(data.dropFirst(2 * Self.partSize))
    try await writer.finish()
    #expect(caller.held == 0 && memory.held == 0)
    #expect(try await Self.download(drive, "memory/given.bin") == data)
    try await Self.clean(drive)
  }

  /// With little memory, fewer parts go at once, down to one, and the upload still gets there.
  @Test func sendsFewerPartsWhenMemoryIsShort() async throws {
    let memory = TestMemory(most: 12 * 1_048_576), drive = Self.drive(.azure), data = Self.random(40_000_000)
    let writer = try await CloudMemoryScope.$current.withValue(memory) {
      try await drive.write(to: "memory/short.bin", size: Int64(data.count), resuming: nil) { _ in }
    }
    try await writer.write(data)
    try await writer.finish()
    #expect(memory.peak <= 12 * 1_048_576 && memory.held == 0)
    #expect(try await Self.download(drive, "memory/short.bin") == data)
    try await Self.clean(drive)
  }

  /// SFTP's blocks on their way are counted as one room for all of them.
  @Test func countsWhatSFTPKeeps() async throws {
    let memory = TestMemory(), drive = Self.drive(.sftp), data = Self.random(Self.inParts)
    let writer = try await CloudMemoryScope.$current.withValue(memory) {
      try await drive.write(to: "memory/sftp.bin", size: Int64(data.count), resuming: nil) { _ in }
    }
    try await writer.write(data.prefix(1_000_000))
    #expect(memory.held == writer.memoryNeed)
    try await writer.write(data.dropFirst(1_000_000))
    try await writer.finish()
    #expect(memory.held == 0 && memory.peak == writer.memoryNeed)
    try await Self.clean(drive)
  }

  /// FTP's pipe keeps each chunk counted until the connection has taken all of it, and gives everything back when it stops.
  @Test func ftpGivesBackWhatTheConnectionTook() async throws {
    let memory = TestMemory(), pipe = BytePipe(capacity: 1_000)
    let first = try #require(memory.holdNow(600)), second = try #require(memory.holdNow(600))
    #expect(await pipe.write(Data(count: 600), counted: Counted(given: first, bytes: 600)))
    #expect(await pipe.write(Data(repeating: 7, count: 600), counted: Counted(given: second, bytes: 600)))
    var buffer = [UInt8](repeating: 0, count: 500)
    #expect(buffer.withUnsafeMutableBytes { pipe.read(into: $0) } == 500)
    #expect(memory.held == 1_200)
    #expect(buffer.withUnsafeMutableBytes { pipe.read(into: $0) } == 100)
    #expect(memory.held == 600)
    #expect(buffer.withUnsafeMutableBytes { pipe.read(into: $0) } == 500 && buffer.allSatisfy { $0 == 7 })
    pipe.stop()
    #expect(memory.held == 0)
    #expect(!(await pipe.write(Data(count: 10))))
  }
}

/// Memory for one test, which notes the most that was ever counted at once.
final class TestMemory: CloudMemoryAccount {
  private struct State {
    var held = 0
    var peak = 0
    var waiting: [UUID: CheckedContinuation<Void, Never>] = [:]
  }
  private let state = Mutex(State())
  let most: Int

  init(most: Int = 1 << 40) { self.most = most }

  var held: Int { state.withLock { $0.held } }
  var peak: Int { state.withLock { $0.peak } }

  func hold(_ bytes: Int) async -> (any CloudMemoryHold)? {
    guard bytes <= most else { return nil }
    while !Task.isCancelled {
      if let hold = holdNow(bytes) { return hold }
      let id = UUID()
      await withTaskCancellationHandler {
        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
          let isFree = state.withLock { state in
            guard state.held + bytes > most, !Task.isCancelled else { return true }
            state.waiting[id] = continuation
            return false
          }
          if isFree { continuation.resume() }
        }
      } onCancel: {
        state.withLock { $0.waiting.removeValue(forKey: id) }?.resume()
      }
    }
    return nil
  }

  func holdNow(_ bytes: Int) -> (any CloudMemoryHold)? {
    let isGiven = state.withLock { state in
      guard state.held + bytes <= most else { return false }
      state.held += bytes
      state.peak = max(state.peak, state.held)
      return true
    }
    return isGiven ? TestHold(self, bytes) : nil
  }

  func close() {}

  fileprivate func give(_ bytes: Int) {
    let waiting = state.withLock { state in
      state.held -= bytes
      defer { state.waiting = [:] }
      return Array(state.waiting.values)
    }
    // They look again whether there's room for them now.
    for continuation in waiting { continuation.resume() }
  }
}

private final class TestHold: CloudMemoryHold {
  private let memory: TestMemory
  private let left: Mutex<Int>

  init(_ memory: TestMemory, _ bytes: Int) {
    self.memory = memory
    left = Mutex(bytes)
  }

  func release(_ bytes: Int) {
    let given = left.withLock { left in
      let given = min(max(bytes, 0), left)
      left -= given
      return given
    }
    if given > 0 { memory.give(given) }
  }

  deinit { release(.max) }
}

/// Stands between the SFTP client and the real server, and does what a faulty server would do to what goes past. It can
/// also offer "check-file" for SHA-256, which it then works out itself, of the file on the disk.
private final class Meddler: SFTPTransport {
  private struct State {
    /// From the server, not yet whole messages.
    var incoming = Data()
    /// Whole messages for the client.
    var outgoing = Data()
    /// Requests for a checksum that went to the server as asking about the file instead, with the file's path.
    var checks: [UInt32: String] = [:]
    var writes = 0
  }
  private let inner: any SFTPTransport
  private let faults: Faults
  private let offersChecksums: Bool
  private let state = Mutex(State())

  init(_ inner: any SFTPTransport, faults: Faults, offersChecksums: Bool) {
    self.inner = inner
    self.faults = faults
    self.offersChecksums = offersChecksums
  }

  func hostKey() -> String? { inner.hostKey() }
  func problem() -> CloudError { inner.problem() }
  func stop() { inner.stop() }

  /// Each call is one whole message from the client.
  func write(_ data: Data) throws {
    var message = [UInt8](data)
    guard message.count >= 9 else { return try inner.write(data) }
    let id = Array(message[5..<9])
    var at = 9
    switch message[4] {
    case 200 where offersChecksums:
      guard Self.string(message, &at) == Array("check-file-name".utf8), let path = Self.string(message, &at) else { break }
      state.withLock { $0.checks[Self.number(id)] = String(decoding: path, as: UTF8.self) }
      message = Self.message(17, id + Self.field(path))
    case 6:
      // Write: handle, offset, data.
      guard Self.string(message, &at) != nil, at + 12 <= message.count else { break }
      let length = Int(Self.number(Array(message[at + 8..<at + 12]))), start = at + 12
      guard length > 0, start + length <= message.count else { break }
      let count = state.withLock { state in
        state.writes += 1
        return state.writes
      }
      if faults.happens(.changesByte) {
        message[start + length / 2] ^= 0x20
      } else if count > 1, faults.happens(.losesPart) {
        // Writes nothing there, which leaves a hole.
        message = Self.message(6, Array(message[5..<at + 8]) + [0, 0, 0, 0])
      }
    case 10:
      // Changing a file's attributes: handle, then its size first.
      guard Self.string(message, &at) != nil, at + 12 <= message.count, message[at + 3] & 1 == 1 else { break }
      let size = Self.long(Array(message[at + 4..<at + 12]))
      if size > 1_000, faults.happens(.cutsFile) { message.replaceSubrange(at + 4..<at + 12, with: Self.bytes(size - 1_000)) }
    default: break
    }
    try inner.write(Data(message))
  }

  func read(upTo count: Int) -> Data? {
    while true {
      let ready = state.withLock { state -> Data? in
        guard !state.outgoing.isEmpty else { return nil }
        let part = Data(state.outgoing.prefix(count))
        state.outgoing = Data(state.outgoing.dropFirst(part.count))
        return part
      }
      if let ready { return ready }
      // No more than the message's rest: a Mac's ssh is waited for until it has sent all that's asked for.
      let missing = state.withLock { state in
        state.incoming.count < 4 ? 4 - state.incoming.count : 4 + Int(Self.number(Array(state.incoming.prefix(4)))) - state.incoming.count
      }
      guard let more = inner.read(upTo: missing), !more.isEmpty else { return nil }
      state.withLock { state in
        state.incoming += more
        while state.incoming.count >= 4 {
          let length = Int(Self.number(Array(state.incoming.prefix(4))))
          guard state.incoming.count >= 4 + length else { break }
          let message = Array(state.incoming.prefix(4 + length))
          state.incoming = Data(state.incoming.dropFirst(4 + length))
          state.outgoing += Data(changed(message, &state.checks))
        }
      }
    }
  }

  /// A message from the server, as the client gets it.
  private func changed(_ message: [UInt8], _ checks: inout [UInt32: String]) -> [UInt8] {
    guard message.count >= 9 else { return message }
    switch message[4] {
    case 2 where offersChecksums:
      // The greeting offers check-file, for SHA-256.
      return Self.message(2, Array(message[5...]) + Self.field(Array("check-file".utf8)) + Self.field(Array("sha256".utf8)))
    case 101, 105:
      guard let path = checks.removeValue(forKey: Self.number(Array(message[5..<9]))), let file = try? Data(contentsOf: URL(filePath: path)) else {
        return message
      }
      return Self.message(201, Array(message[5..<9]) + Self.field(Array("check-file".utf8)) + Self.field(Array("sha256".utf8)) + Array(SHA256.hash(data: file)))
    default: return message
    }
  }

  private static func number(_ bytes: [UInt8]) -> UInt32 { bytes.reduce(0) { $0 << 8 | UInt32($1) } }
  private static func long(_ bytes: [UInt8]) -> UInt64 { bytes.reduce(0) { $0 << 8 | UInt64($1) } }
  private static func bytes(_ value: UInt32) -> [UInt8] { withUnsafeBytes(of: value.bigEndian) { Array($0) } }
  private static func bytes(_ value: UInt64) -> [UInt8] { withUnsafeBytes(of: value.bigEndian) { Array($0) } }
  private static func field(_ data: [UInt8]) -> [UInt8] { bytes(UInt32(data.count)) + data }
  private static func message(_ kind: UInt8, _ rest: [UInt8]) -> [UInt8] { bytes(UInt32(rest.count + 1)) + [kind] + rest }

  /// The string at `at`, which then moves past it. Nil if there's none.
  private static func string(_ message: [UInt8], _ at: inout Int) -> [UInt8]? {
    guard at + 4 <= message.count else { return nil }
    let length = Int(number(Array(message[at..<at + 4])))
    guard length <= message.count - at - 4 else { return nil }
    defer { at += 4 + length }
    return Array(message[at + 4..<at + 4 + length])
  }
}
