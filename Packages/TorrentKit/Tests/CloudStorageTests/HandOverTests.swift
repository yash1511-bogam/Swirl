import CryptoKit
import Foundation
import Synchronization
import Testing
@testable import CloudStorage

/// Parts of uploads that the system sends instead of Swirl: each is prepared as a request that needs nothing more from
/// Swirl, sent by someone else from its file, judged as Swirl judges its own, and never sent twice, also across a launch.
@Suite("Parts that the system sends", .serialized, .timeLimit(.minutes(3)))
struct HandOverTests {
  enum Kind: String, CaseIterable, Sendable { case s3, backblaze, r2, gcs, azure }

  /// Sends prepared parts the way iOS does: from what was put in their files, with nothing but the request. It can also
  /// hold them back, as the system does while it waits, and take them back, as when the route changes.
  final class Sender: PartTransport {
    enum Mode: Sendable { case sends, holds, takesBack }
    struct Sent: Sendable {
      var request: PreparedRequest
      var key: String
    }

    let mode: Mutex<Mode>
    let sent = Mutex<[Sent]>([])
    private let files = Mutex<[String: Data]>([:])
    private let session: URLSession = {
      let configuration = URLSessionConfiguration.ephemeral
      configuration.protocolClasses = [SimulatedServices.self]
      return URLSession(configuration: configuration)
    }()

    init(_ mode: Mode = .sends) { self.mode = Mutex(mode) }

    func takes(_ source: CloudHandOver.Source) -> Bool { source == .file }
    var room: Int64 { 1 << 30 }
    var kept: Int { files.withLock { $0.count } }

    func send(_ request: PreparedRequest, body: Data, key: String) async throws {
      files.withLock { $0[key] = body }
      try await resend(request, key: key)
    }

    func resend(_ request: PreparedRequest, key: String) async throws {
      sent.withLock { $0.append(Sent(request: request, key: key)) }
      switch mode.withLock({ $0 }) {
      case .sends: Task { _ = await self.perform(request, key: key, delivering: true) }
      case .holds: break
      case .takesBack: CloudHandOver.failed(key, CloudHandOver.TakenBack())
      }
    }

    func discard(_ key: String) { _ = files.withLock { $0.removeValue(forKey: key) } }

    /// Sends a part that was given to it, as the system would, and says what the service answered.
    @discardableResult
    func perform(_ request: PreparedRequest, key: String, delivering: Bool) async -> PreparedAnswer? {
      guard let body = files.withLock({ $0[key] }) else { return nil }
      do {
        let (data, response) = try await session.upload(for: request.urlRequest, from: body)
        guard let http = response as? HTTPURLResponse else { throw URLError(.badServerResponse) }
        let answer = PreparedAnswer(http, body: data)
        if delivering { CloudHandOver.answered(key, with: answer) }
        return answer
      } catch {
        if delivering { CloudHandOver.failed(key, error) }
        return nil
      }
    }
  }

  private static let s3 = SimulatedS3(host: "s3.handed.test")
  private static let backblaze = SimulatedS3(host: "b2.handed.test", keepsVersions: true, refusesChecksums: true, refusesConditions: true)
  private static let r2 = SimulatedS3(host: "r2.handed.test", style: .cloudflare)
  private static let gcs = SimulatedS3(host: "gcs.handed.test", style: .google)
  private static let azure = SimulatedAzure()
  private static let ready: Void = {
    SimulatedServices.add(s3, at: "s3.handed.test")
    SimulatedServices.add(backblaze, at: "b2.handed.test")
    SimulatedServices.add(r2, at: "r2.handed.test")
    SimulatedServices.add(gcs, at: "gcs.handed.test")
    SimulatedServices.add(azure, at: "azure.handed.test")
  }()

  /// Large enough for several parts everywhere.
  private static let file = Data((0..<21_000_000).map { UInt8(truncatingIfNeeded: ($0 &* 31) ^ ($0 >> 9)) })

  private static func drive(_ kind: Kind) -> any CloudDrive {
    _ = ready
    let keys: [CloudField: String] = [.keyID: "key", .secretKey: "good"]
    func s3(_ provider: CloudProvider, _ host: String) -> S3Drive {
      S3Drive(
        CloudAccount(provider: provider, name: "", values: keys), bucket: "films", endpoint: EndpointFinder(host: host, region: "auto"),
        partSize: 5 * 1_048_576)
    }
    switch kind {
    case .s3: return s3(.s3, "s3.handed.test")
    case .backblaze: return s3(.backblaze, "b2.handed.test")
    case .r2: return s3(.r2, "r2.handed.test")
    case .gcs: return s3(.gcs, "gcs.handed.test")
    case .azure:
      return AzureDrive(
        CloudAccount(provider: .azure, name: "", values: [.accountName: "films", .secretKey: SimulatedAzure.key, .bucket: "container"]),
        endpoint: "https://azure.handed.test", partSize: 4 * 1_048_576)
    }
  }

  private static func stored(_ kind: Kind, _ path: String) -> Data? {
    switch kind {
    case .s3: s3.file(path)
    case .backblaze: backblaze.file(path)
    case .r2: r2.file(path)
    case .gcs: gcs.file(path)
    case .azure: azure.file(path)
    }
  }

  /// Writes the file with a writer for files on this device, whose parts the system takes.
  private static func upload(_ data: Data, to path: String, in drive: any CloudDrive) async throws -> CloudReceipt? {
    try await CloudHandOver.$source.withValue(.file) {
      let writer = try await drive.write(to: path, size: Int64(data.count), resuming: nil) { _ in }
      var offset = 0
      while offset < data.count {
        let end = min(offset + 1_048_576, data.count)
        try await writer.write(data[offset..<end])
        offset = end
      }
      try await writer.finish()
      return await writer.receipt
    }
  }

  @Test("Every service that can takes a file whose parts the system sends, and it's checked", arguments: Kind.allCases)
  func everyService(_ kind: Kind) async throws {
    CloudHandOver.reset()
    let sender = Sender()
    CloudHandOver.use(sender, notes: nil)
    defer { CloudHandOver.use(nil, notes: nil) }
    let drive = Self.drive(kind), path = "Handed/\(kind.rawValue).bin"
    #expect(drive.canHandOverUploads)
    let receipt = try await Self.upload(Self.file, to: path, in: drive)

    #expect(receipt?.verification == .checked)
    #expect(Self.stored(kind, receipt?.path ?? path) == Self.file)
    let sent = sender.sent.withLock { $0 }
    #expect(sent.count >= 3)
    // Each part proves who's sending with its address, which lasts long enough.
    for part in sent {
      #expect(part.request.headers["Authorization"] == nil)
      #expect((part.request.expires ?? .distantPast) > .now + 30 * 60)
    }
    // Each part's file is removed as soon as the service confirmed it.
    #expect(sender.kept == 0)
    #expect(CloudHandOver.waiting == 0)
  }

  @Test("A small file goes as an upload of one part, which the system can send")
  func smallFile() async throws {
    CloudHandOver.reset()
    let sender = Sender()
    CloudHandOver.use(sender, notes: nil)
    defer { CloudHandOver.use(nil, notes: nil) }
    let small = Data(Self.file.prefix(300_000))
    let receipt = try await Self.upload(small, to: "Handed/small.bin", in: Self.drive(.s3))
    #expect(receipt?.verification == .checked)
    #expect(Self.s3.file("Handed/small.bin") == small)
    #expect(sender.sent.withLock { $0.count } == 1)
  }

  @Test("Transfers keep their parts while Swirl may send them itself")
  func streamsStay() async throws {
    CloudHandOver.reset()
    let sender = Sender()
    CloudHandOver.use(sender, notes: nil)
    defer { CloudHandOver.use(nil, notes: nil) }
    let writer = try await Self.drive(.s3).write(to: "Handed/stream.bin", size: Int64(Self.file.count), resuming: nil) { _ in }
    try await writer.write(Self.file)
    try await writer.finish()
    #expect(Self.s3.file("Handed/stream.bin") == Self.file)
    #expect(sender.sent.withLock { $0.isEmpty })
  }

  @Test("A part that arrived damaged goes again, with a request prepared anew")
  func damagedPart() async throws {
    CloudHandOver.reset()
    let sender = Sender()
    CloudHandOver.use(sender, notes: nil)
    defer {
      CloudHandOver.use(nil, notes: nil)
      Self.s3.faults.reset()
    }
    Self.s3.faults.set(.changesByte)
    let receipt = try await Self.upload(Self.file, to: "Handed/damaged.bin", in: Self.drive(.s3))
    #expect(receipt?.verification == .checked)
    #expect(Self.s3.file("Handed/damaged.bin") == Self.file)
    // Five parts, and the one that the service got differently once more.
    #expect(sender.sent.withLock { $0.count } == 6)
  }

  @Test("A part the system had to give back stops the upload for a moment, which then goes Swirl's own way")
  func takenBack() async throws {
    CloudHandOver.reset()
    let sender = Sender(.takesBack)
    CloudHandOver.use(sender, notes: nil)
    defer { CloudHandOver.use(nil, notes: nil) }
    await #expect(throws: CloudError.offline) { try await Self.upload(Self.file, to: "Handed/back.bin", in: Self.drive(.azure)) }
    // The other parts stop a moment later, and let go of their files.
    for _ in 0..<200 where sender.kept > 0 || CloudHandOver.waiting > 0 { try await Task.sleep(for: .milliseconds(10)) }
    #expect(sender.kept == 0)
    #expect(CloudHandOver.waiting == 0)
  }

  /// The system sent all of a file's parts, but Swirl ended before it heard the answer to the last one. The next launch goes
  /// on from the checkpoint, and doesn't send that part again: it takes the answer that was noted meanwhile, or waits for it.
  @Test("After a launch, what the system sent isn't sent again", arguments: [true, false])
  func nothingTwice(_ isAnswered: Bool) async throws {
    CloudHandOver.reset()
    let sender = Sender(.holds)
    CloudHandOver.use(sender, notes: nil)
    defer {
      CloudHandOver.use(nil, notes: nil)
      Self.s3.faults.reset()
    }
    let drive = Self.drive(.s3), path = "Handed/again-\(isAnswered).bin", data = Data(Self.file.prefix(12 * 1_048_576))
    // The first launch: three parts go to the system, which answers the first two while Swirl is there to hear it.
    let first = try await CloudHandOver.$source.withValue(.file) { try await drive.write(to: path, size: Int64(data.count), resuming: nil) { _ in } }
    try await first.write(data)
    let finishing = Task { try await first.finish() }
    var held: [Sender.Sent] = []
    for _ in 0..<500 where held.count < 3 {
      try await Task.sleep(for: .milliseconds(10))
      held = sender.sent.withLock { $0 }
    }
    try #require(held.count == 3)
    // In the order of the file, which isn't always the one they were sent in.
    func number(_ sent: Sender.Sent) -> Int {
      let items = URLComponents(url: sent.request.url, resolvingAgainstBaseURL: false)?.queryItems ?? []
      return items.first { $0.name == "partNumber" }?.value.flatMap { Int($0) } ?? 0
    }
    held.sort { number($0) < number($1) }
    try #require(held.map(number) == [1, 2, 3])
    for part in held.prefix(2) { await sender.perform(part.request, key: part.key, delivering: true) }
    var checkpoint: CloudCheckpoint?
    for _ in 0..<500 where checkpoint?.offset != 10 * 1_048_576 {
      try await Task.sleep(for: .milliseconds(10))
      checkpoint = await first.checkpoint()
    }
    let noted = try #require(checkpoint)
    #expect(noted.offset == 10 * 1_048_576)
    // The last part arrives at the service, but its answer only comes once Swirl was ended.
    let last = try #require(await sender.perform(held[2].request, key: held[2].key, delivering: false))
    for _ in 0..<500 where CloudHandOver.waiting < 1 { try await Task.sleep(for: .milliseconds(10)) }
    CloudHandOver.reset()
    _ = await finishing.result

    // The next launch knows what the first one noted, and what the system still sends.
    let key = CloudHandOver.key(upload: noted.id, index: 2), rest = Data(data.dropFirst(10 * 1_048_576))
    CloudHandOver.note(key, size: rest.count, md5: Data(Insecure.MD5.hash(data: rest)).hexString)
    if isAnswered { CloudHandOver.answered(key, with: last) } else { CloudHandOver.stillSending([key]) }
    let again = Sender()
    CloudHandOver.use(again, notes: nil)
    // A part that went to the service once more would be refused now.
    Self.s3.faults.set(.deniesAccess, times: 10)
    let second = try await CloudHandOver.$source.withValue(.file) { try await drive.write(to: path, size: Int64(data.count), resuming: noted) { _ in } }
    #expect(await second.start == 10 * 1_048_576)
    try await second.write(rest)
    let done = Task { try await second.finish() }
    if !isAnswered {
      try await Task.sleep(for: .milliseconds(50))
      CloudHandOver.answered(key, with: last)
    }
    try await done.value
    #expect(await second.receipt?.verification == .checked)
    #expect(Self.s3.file(path) == data)
    #expect(again.sent.withLock { $0.isEmpty })
  }

  @Test("A presigned request needs no keys, and lasts only as long as it says")
  func presigned() async throws {
    _ = Self.ready
    let signer = S3Signer(keyID: "key", secret: "good", region: "auto"), body = Data("Presigned".utf8)
    let headers = ["content-md5": base64MD5(body)]
    let endpoint = URL(string: "https://s3.handed.test")!
    let session: URLSession = {
      let configuration = URLSessionConfiguration.ephemeral
      configuration.protocolClasses = [SimulatedServices.self]
      return URLSession(configuration: configuration)
    }()
    let fresh = try signer.presigned("PUT", endpoint: endpoint, path: "films/Handed/presigned.txt", headers: headers, lifetime: 3_600)
    #expect(fresh.value(forHTTPHeaderField: "Authorization") == nil)
    let (_, ok) = try await session.upload(for: fresh, from: body)
    #expect((ok as? HTTPURLResponse)?.statusCode == 200)
    #expect(Self.s3.file("Handed/presigned.txt") == body)

    let old = try signer.presigned("PUT", endpoint: endpoint, path: "films/Handed/late.txt", headers: headers, lifetime: 3_600, date: .now - 7_200)
    let (_, late) = try await session.upload(for: old, from: body)
    #expect((late as? HTTPURLResponse)?.statusCode == 403)
    // Changing what it signed breaks it.
    var changed = fresh
    changed.setValue(base64MD5(Data("Other".utf8)), forHTTPHeaderField: "content-md5")
    let (_, wrong) = try await session.upload(for: changed, from: Data("Other".utf8))
    #expect((wrong as? HTTPURLResponse)?.statusCode == 403)
  }

  @Test("What a stranger answers is kept within limits")
  func answerLimits() throws {
    var headers: [String: String] = [:]
    for index in 0..<500 { headers["x-\(index)"] = "value" }
    headers["x-huge"] = String(repeating: "a", count: 100_000)
    let answer = PreparedAnswer(status: 200, headers: headers, body: Data(count: 10 << 20))
    #expect(answer.headers.count <= PreparedAnswer.headerLimit)
    #expect(answer.headers["x-huge"] == nil)
    #expect(answer.body.count == PreparedAnswer.bodyLimit)
    let decoded = try JSONDecoder().decode(PreparedAnswer.self, from: JSONEncoder().encode(PreparedAnswer(status: 201, headers: ["ETag": "\"a\""], body: Data([1]))))
    #expect(decoded.status == 201 && decoded.headers["ETag"] == "\"a\"" && decoded.body == Data([1]))
  }
}
