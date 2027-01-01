#if os(Android) || os(Linux)
import Crypto
#else
import CryptoKit
#endif
import Foundation
import Synchronization

/// A request for one part of an upload, made ahead so that someone else can send it later: the system's background
/// transfers on iPhone and iPad, while Swirl is in the background or not running at all. It proves by itself who's
/// sending, until `expires`, and needs nothing more from Swirl. Its body is the part, which goes from a file.
public struct PreparedRequest: Sendable, Hashable {
  public var url: URL
  public var method: String
  public var headers: [String: String]
  /// Until when the service takes it. Nil where only the upload at the service ends it.
  public var expires: Date?

  init(url: URL, method: String, headers: [String: String], expires: Date?) {
    self.url = url
    self.method = method
    self.headers = headers
    self.expires = expires
  }

  /// From a request that was made and signed the usual way.
  init(_ request: URLRequest, expires: Date?) throws {
    guard let url = request.url else { throw CloudError.invalidName }
    self.init(url: url, method: request.httpMethod ?? "PUT", headers: request.allHTTPHeaderFields ?? [:], expires: expires)
  }

  /// The request without its body, which goes from the part's file.
  public var urlRequest: URLRequest {
    var request = URLRequest(url: url)
    request.httpMethod = method
    for (name, value) in headers { request.setValue(value, forHTTPHeaderField: name) }
    // Set by hand because the system would otherwise claim it's a web form, which breaks signatures.
    if request.value(forHTTPHeaderField: "Content-Type") == nil { request.setValue("application/octet-stream", forHTTPHeaderField: "Content-Type") }
    return request
  }
}

/// What a service answered to a prepared request, as the system tells it. It comes from a stranger, so only so much of it
/// is kept: an answer to a part is small, and one that was cut can't be taken for a good one.
public struct PreparedAnswer: Sendable, Hashable, Codable {
  public var status: Int
  public var headers: [String: String]
  public var body: Data

  /// More than any service answers to a part.
  public static let bodyLimit = 64 << 10
  static let headerLimit = 100
  static let headerSize = 8 << 10

  public init(status: Int, headers: [String: String], body: Data) {
    self.status = status
    var kept: [String: String] = [:]
    for (name, value) in headers where kept.count < Self.headerLimit && name.utf8.count + value.utf8.count <= Self.headerSize { kept[name] = value }
    self.headers = kept
    self.body = Data(body.prefix(Self.bodyLimit))
  }

  /// From what the system says of a request that ended.
  public init(_ response: HTTPURLResponse, body: Data) {
    var headers: [String: String] = [:]
    for (name, value) in response.allHeaderFields {
      if let name = name as? String, let value = value as? String { headers[name] = value }
    }
    self.init(status: response.statusCode, headers: headers, body: body)
  }

  public init(from decoder: any Decoder) throws {
    let c = try decoder.container(keyedBy: CodingKeys.self)
    self.init(
      status: try c.decode(Int.self, forKey: .status), headers: try c.decode([String: String].self, forKey: .headers), body: try c.decode(Data.self, forKey: .body))
  }

  private enum CodingKeys: String, CodingKey { case status, headers, body }

  /// As the drives judge answers. Where it went doesn't matter to them, only what came back.
  func response(for url: URL?) -> HTTPClient.Response? {
    guard let url = url ?? URL(string: "https://handed.invalid"),
      let http = HTTPURLResponse(url: url, statusCode: status, httpVersion: "HTTP/1.1", headerFields: headers)
    else { return nil }
    return (body, http)
  }
}

/// Sends prepared parts outside Swirl's own connections: the system's background transfers on iPhone and iPad. The app sets
/// one with `CloudHandOver.use(_:notes:)` and tells what became of each part with `CloudHandOver.answered(_:with:)` and
/// `CloudHandOver.failed(_:_:)`.
public protocol PartTransport: Sendable {
  /// Whether it takes parts of this kind now. Never while the route for cloud traffic goes anything but direct: the system
  /// sends them itself, which can't go through Swirl's relay or keep to one interface.
  func takes(_ source: CloudHandOver.Source) -> Bool
  /// How many more bytes of parts it can keep in files now.
  var room: Int64 { get }
  /// Puts the part in a file that the system can read, and gives the system the request with it. The answer comes later.
  func send(_ request: PreparedRequest, body: Data, key: String) async throws
  /// Sends the part in its file once more, with a request that was prepared anew.
  func resend(_ request: PreparedRequest, key: String) async throws
  /// Stops sending a part, if it's still on its way, and removes its file.
  func discard(_ key: String)
}

/// Parts of uploads that the system sends instead of Swirl. A writer prepares each part as a request that needs nothing
/// more from Swirl, the transport puts the part in a file and gives both to the system, and the service's answer is judged
/// when it comes, the same way as for the parts Swirl sends itself. So each part is noted once, whichever way it went, and
/// the upload is put together and checked as usual.
///
/// What the system answered while no writer waited for it is noted in an encrypted file. A writer of a later launch goes on
/// from the last checkpoint, and takes those answers for the parts after it instead of sending them again, as long as they
/// are the same bytes. A part that the system still sends is waited for.
public enum CloudHandOver {
  /// What a writer sends.
  public enum Source: Sendable {
    /// A file on this device, whose parts go to the system whenever it takes them.
    case file
    /// A transfer's file, which needs its peers, so its parts only go to the system while Swirl is about to be suspended.
    case stream
  }

  /// What the writers that are made in this task send.
  @TaskLocal public static var source = Source.stream

  /// A part the transport had to take back, such as when the route stopped going direct. It goes Swirl's own way then.
  public struct TakenBack: Error, Sendable {
    public init() {}
  }

  /// How many parts of one file the system may have at once, where the service takes them side by side.
  static let mostAtOnce = 64
  /// How often a part goes again: after damage on the way, a signature that ran out, or a network that failed.
  static let attempts = 6
  /// The most answers that are noted, and for how long. Prepared requests last a week at most.
  static let most = 4_096
  static let keptFor: TimeInterval = 8 * 24 * 60 * 60

  struct Entry: Codable, Sendable {
    var key: String
    var size: Int
    var md5: String
    /// Nil while the system sends it.
    var answer: PreparedAnswer?
    var date: Date
  }

  private struct Waiter {
    var continuation: CheckedContinuation<PreparedAnswer, any Error>
    var sent: @Sendable (Int64) -> Void
  }

  private struct State {
    var transport: (any PartTransport)?
    var entries: [String: Entry] = [:]
    var waiters: [String: Waiter] = [:]
    /// Why parts failed before anyone waited for them, such as when the system refused one at once.
    var failures: [String: any Error] = [:]
    /// What the system said it still sends, after a launch. Until then nothing noted counts as on its way.
    var sending: Set<String>?
    var file: SecretFile<[Entry]>?
    /// Nothing is saved over a file that couldn't be read, so that its notes aren't lost.
    var isLoaded = true
    var version = 0
  }

  private static let state = Mutex(State())
  private static let queue = DispatchQueue(label: "Swirl.cloud-handover", qos: .utility)

  // MARK: What the app tells

  /// Who sends parts from now on, and where the answers that nobody waited for are noted. Done once, when the app starts.
  public static func use(_ transport: (any PartTransport)?, notes url: URL?) {
    let file = url.map { SecretFile<[Entry]>(url: $0) }
    state.withLock { state in
      state.transport = transport
      state.file = file
      state.isLoaded = file == nil
    }
    guard let file else { return }
    queue.async {
      let saved: [Entry]?
      do { saved = try file.load() } catch { return }
      state.withLock { state in
        let oldest = Date.now - keptFor
        for entry in saved ?? [] where entry.date > oldest && state.entries[entry.key] == nil { state.entries[entry.key] = entry }
        state.isLoaded = true
        trim(&state)
      }
      save()
    }
  }

  /// The service's answer to a part, as the system tells it. Whoever waits for it judges it. Otherwise it's noted for a writer
  /// that comes later, if the part was noted when it was handed over.
  public static func answered(_ key: String, with answer: PreparedAnswer) {
    let waiter = state.withLock { state -> Waiter? in
      if let waiter = state.waiters.removeValue(forKey: key) { return waiter }
      guard state.entries[key] != nil else { return nil }
      state.entries[key]?.answer = answer
      state.entries[key]?.date = .now
      return nil
    }
    if let waiter { waiter.continuation.resume(returning: answer) } else { save() }
  }

  /// The system couldn't send a part: the network failed, or the transport took it back (`TakenBack`).
  public static func failed(_ key: String, _ error: any Error) {
    let waiter = state.withLock { state -> Waiter? in
      if let waiter = state.waiters.removeValue(forKey: key) { return waiter }
      if state.entries[key] != nil { state.failures[key] = error }
      return nil
    }
    waiter?.continuation.resume(throwing: error)
  }

  /// How much of a part the system has sent so far.
  public static func progressed(_ key: String, _ bytes: Int64) {
    state.withLock { $0.waiters[key]?.sent }?(bytes)
  }

  /// What the system still sends, after a launch. The other parts that were on their way are gone, such as after the app was
  /// closed from the app switcher, and go again.
  public static func stillSending(_ keys: Set<String>) {
    let changed = state.withLock { state -> Bool in
      state.sending = keys
      let lost = state.entries.values.filter { $0.answer == nil && !keys.contains($0.key) && state.waiters[$0.key] == nil }.map(\.key)
      for key in lost { state.entries[key] = nil }
      return !lost.isEmpty
    }
    if changed { save() }
  }

  /// How many parts wait for the system's answer in this process.
  public static var waiting: Int { state.withLock { $0.waiters.count } }

  // MARK: What the writers ask

  /// Whether a part of this size goes to the system now.
  static func takes(_ source: Source, size: Int) -> Bool {
    // A certificate the person accepted is only known to Swirl's own connections.
    guard ServerTrust.current == nil, let transport = state.withLock({ $0.transport }) else { return false }
    return transport.takes(source) && Int64(size) <= transport.room
  }

  /// Stays the same for a part between launches, and says nothing of the upload's address, which can be a secret.
  static func key(upload id: String, index: Int) -> String {
    Data(SHA256.hash(data: Data("\(id)\n\(index)".utf8)).prefix(16)).hexString
  }

  /// A part that the system sent before, while no writer waited for it, if these are its bytes: what the service said of it.
  /// For writers that send their parts themselves, so that nothing goes twice after a launch.
  static func adopted(index: Int, upload id: String, data: Data, of service: PartService) async -> PartRecord? {
    guard let accept = service.accept, state.withLock({ !$0.entries.isEmpty }) else { return nil }
    let key = Self.key(upload: id, index: index)
    let md5 = Data(Insecure.MD5.hash(data: data)).hexString
    let answer = state.withLock { state -> PreparedAnswer? in
      guard let entry = state.entries[key], entry.size == data.count, entry.md5 == md5 else { return nil }
      return entry.answer
    }
    guard let answer, let response = answer.response(for: nil) else { return nil }
    let part = PreparedPart(index: index, size: data.count, sums: Checksums.of(data, service.partSums.union([.md5])))
    guard let record = try? await accept(id, part, response) else { return nil }
    finish(key, discarding: true, by: state.withLock { $0.transport })
    return record
  }

  /// Sends one part through the system, and judges its answer as Swirl's own way would. It goes again with a request that was
  /// prepared anew when it was damaged on the way, its signature ran out or the network failed, a few times.
  /// - Parameters:
  ///   - bytes: Let go of once they're in their file.
  ///   - released: Called then, so that the part's memory can go back while it's on its way.
  static func send(
    _ bytes: PartBytes, index: Int, upload id: String, of service: PartService, sent: @escaping @Sendable (Int64) -> Void,
    released: @escaping @Sendable () async -> Void
  ) async throws -> PartRecord {
    guard let prepare = service.prepare, let accept = service.accept, let transport = state.withLock({ $0.transport }), var payload = bytes.take() else {
      throw CloudError.busy
    }
    let part = PreparedPart(index: index, size: payload.count, sums: Checksums.of(payload, service.partSums.union([.md5])))
    let key = Self.key(upload: id, index: index), md5 = part.sums[.md5]?.hexString ?? ""
    let earlier = state.withLock { state -> (answer: PreparedAnswer?, isOnItsWay: Bool)? in
      guard let entry = state.entries[key], entry.size == part.size, entry.md5 == md5 else { return nil }
      return (entry.answer, entry.answer == nil && state.sending?.contains(key) == true)
    }
    // Answered while nobody was there to hear it, such as before Swirl was started again.
    if let answer = earlier?.answer, let response = answer.response(for: nil), let record = try? await accept(id, part, response) {
      finish(key, discarding: true, by: transport)
      await released()
      sent(Int64(part.size))
      return record
    }
    var request: PreparedRequest?
    if earlier?.isOnItsWay != true {
      let prepared = try await prepare(id, part)
      // Noted before the system has it, so that a later launch knows to look for its answer.
      note(key, size: part.size, md5: md5)
      do { try await transport.send(prepared, body: payload, key: key) } catch {
        finish(key, discarding: true, by: transport)
        throw error
      }
      request = prepared
    }
    // The bytes are in their file now, and their memory goes back while the system sends them.
    payload = Data()
    await released()
    var attempt = 1
    do {
      while true {
        let failure: any Error
        do {
          let answer = try await wait(for: key, sent: sent)
          guard let response = answer.response(for: request?.url) else { throw CloudError.busy }
          // As for Swirl's own requests: the service has a bad moment, and it goes again.
          if [408, 429, 500, 502, 503, 504].contains(answer.status) { throw CloudError.busy }
          let record = try await accept(id, part, response)
          finish(key, discarding: true, by: transport)
          sent(Int64(part.size))
          return record
        } catch {
          failure = error
        }
        guard attempt < attempts, isWorthTryingAgain(failure, request) else { throw failure }
        attempt += 1
        try await Task.sleep(for: .seconds(Double(1 << min(attempt, 6)) * Double.random(in: 0.8...1.2)))
        let prepared = try await prepare(id, part)
        try await transport.resend(prepared, key: key)
        request = prepared
      }
    } catch {
      finish(key, discarding: true, by: transport)
      throw meaning(of: error)
    }
  }

  // MARK: Inside

  private static func wait(for key: String, sent: @escaping @Sendable (Int64) -> Void) async throws -> PreparedAnswer {
    try await withTaskCancellationHandler {
      try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<PreparedAnswer, any Error>) in
        let early = state.withLock { state -> Result<PreparedAnswer, any Error>? in
          if let failure = state.failures.removeValue(forKey: key) { return .failure(failure) }
          // Answered before anyone waited, such as while this process started.
          if let answer = state.entries[key]?.answer {
            state.entries[key]?.answer = nil
            return .success(answer)
          }
          if Task.isCancelled { return .failure(CancellationError()) }
          state.waiters[key] = Waiter(continuation: continuation, sent: sent)
          return nil
        }
        if let early { continuation.resume(with: early) }
      }
    } onCancel: {
      let waiter = state.withLock { $0.waiters.removeValue(forKey: key) }
      waiter?.continuation.resume(throwing: CancellationError())
    }
  }

  /// Whether a part goes again after this: problems that pass, and a signature that ran out meanwhile.
  private static func isWorthTryingAgain(_ error: any Error, _ request: PreparedRequest?) -> Bool {
    if error is CancellationError || error is TakenBack { return false }
    guard let known = CloudError.from(error) as? CloudError else { return false }
    if known.isTemporary { return true }
    guard known == .accessDenied || known == .invalidCredentials else { return false }
    // Nil: the system still had it from before, and nobody knows anymore how long it lasted.
    return request?.expires.map { $0 < .now + 60 } ?? true
  }

  /// In the words the uploads use. A part that was taken back goes again Swirl's own way, so it's only a moment's problem.
  private static func meaning(of error: any Error) -> any Error {
    if error is TakenBack { return CloudError.offline }
    return error is URLError ? CloudError.from(error) : error
  }

  static func note(_ key: String, size: Int, md5: String) {
    state.withLock { state in
      state.entries[key] = Entry(key: key, size: size, md5: md5, date: .now)
      trim(&state)
    }
    save()
  }

  /// Forgets everything, as a process that ended would, and stops everyone who waits. Only tests do this.
  static func reset() {
    let waiters = state.withLock { state -> [Waiter] in
      let waiters = Array(state.waiters.values)
      state = State()
      return waiters
    }
    for waiter in waiters { waiter.continuation.resume(throwing: CancellationError()) }
  }

  /// The part was taken, or given up: its note goes, and so does its file.
  private static func finish(_ key: String, discarding: Bool, by transport: (any PartTransport)? = nil) {
    let wasNoted = state.withLock { state -> Bool in
      state.failures[key] = nil
      return state.entries.removeValue(forKey: key) != nil
    }
    if discarding { transport?.discard(key) }
    if wasNoted { save() }
  }

  private static func trim(_ state: inout State) {
    guard state.entries.count > most else { return }
    let waited = Set(state.waiters.keys)
    let oldest = state.entries.values.filter { !waited.contains($0.key) }.sorted { $0.date < $1.date }.prefix(state.entries.count - most)
    for entry in oldest { state.entries[entry.key] = nil }
  }

  /// Writes the notes in the background. Only the newest version is written, if several wait.
  private static func save() {
    let (file, entries, version) = state.withLock { state -> (SecretFile<[Entry]>?, [Entry], Int) in
      state.version += 1
      return (state.isLoaded ? state.file : nil, Array(state.entries.values), state.version)
    }
    guard let file else { return }
    queue.async {
      guard state.withLock({ $0.version == version }) else { return }
      if entries.isEmpty { try? file.delete() } else { try? file.save(entries) }
    }
  }
}

/// What a request for a part is made of, besides the bytes, which go from a file.
struct PreparedPart: Sendable {
  var index: Int
  var size: Int
  /// Worked out from the bytes before they went into the file: the service's own, and MD5.
  var sums: [Checksum: Data]
}

/// A part's bytes, which are let go of once they're in their file, while the part is still on its way.
final class PartBytes: Sendable {
  private let data: Mutex<Data?>

  init(_ data: Data) { self.data = Mutex(data) }

  func take() -> Data? {
    data.withLock { data in
      let taken = data
      data = nil
      return taken
    }
  }
}

extension PartService {
  /// Whether its parts can go as prepared requests, sent by someone else.
  var canHandOver: Bool { prepare != nil && accept != nil }
  /// How many parts may be on their way at once while the system sends them. Their memory goes back as soon as they're in
  /// their files, so more go than this process sends itself, unless the service takes them only one after another.
  var handedAtOnce: Int { atOnce <= 1 ? 1 : max(atOnce, CloudHandOver.mostAtOnce) }
}

extension CloudDrive {
  /// Whether the system can send uploads to this service while Swirl isn't running, where it offers that (iPhone and iPad).
  /// SFTP, FTP, WebDAV and SMB need Swirl's own connections.
  public var canHandOverUploads: Bool {
    // An encrypted connection's parts go to the service below it, the same way.
    let drive: any CloudDrive = (self as? CryptDrive)?.inner ?? self
    return drive is S3Drive || drive is AzureDrive
  }
}
