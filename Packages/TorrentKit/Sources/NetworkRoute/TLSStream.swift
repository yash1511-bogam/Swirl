#if os(Android) || os(Linux)
import CTLS
import Foundation
import Synchronization
#if os(Android)
import Android
#else
import Glibc
#endif

/// The authorities of `TLSAuthorities` in the library's form, made once and again after a day, so that an update of the
/// system's comes in. The library lets every thread use them once they're made, and they're never changed after.
final class TLSTrust: @unchecked Sendable {
  let pointer: OpaquePointer
  /// How many it took.
  let count: Int
  private let made = ContinuousClock.now

  init?(_ certificates: [Data]) {
    guard let pointer = swirl_trust_new() else { return nil }
    var count = 0
    for der in certificates where !der.isEmpty {
      let added = der.withUnsafeBytes { swirl_trust_add(pointer, $0.baseAddress!.assumingMemoryBound(to: UInt8.self), $0.count) }
      if added == 1 { count += 1 }
    }
    self.pointer = pointer
    self.count = count
  }

  deinit { swirl_trust_free(pointer) }

  private static let kept = Mutex<TLSTrust?>(nil)

  /// The system's, or nil when none could be read, which is tried again the next time.
  static var system: TLSTrust? {
    if let trust = kept.withLock({ $0 }), ContinuousClock.now - trust.made < .seconds(86_400) { return trust }
    #if os(Android)
    // Each person on the device has a number of their own, which their apps' ids start with.
    let sources = TLSAuthorities.sources(environment: ProcessInfo.processInfo.environment, android: true, user: Int(getuid()) / 100_000)
    #else
    let sources = TLSAuthorities.sources(environment: ProcessInfo.processInfo.environment, android: false)
    #endif
    guard let trust = TLSTrust(TLSAuthorities.load(sources)), trust.count > 0 else { return nil }
    kept.withLock { $0 = trust }
    return trust
  }
}

/// TLS over a connection that has none of its own, the stand-in's on Android and Linux: to an HTTPS proxy, and to a player's web
/// address through the relay. The certificate is checked as `CTLS.h` says, and no switch turns that off. The library only ever
/// sees memory: bytes come from `inner` and go back to it, so the connection's binding, its time limits and its closing stay
/// as they are. The library's state for the connection, `client`, is only touched under `state`'s lock, which is why this is
/// unchecked, and what it wrote leaves on `sender`, one after the other, so that records go out in the order they were made.
final class TLSStream: ByteStream, @unchecked Sendable {
  private struct State: Sendable {
    var records = TLSRecords()
    var isOpen = false
    var isClosed = false
  }

  /// One read from the connection: a whole record and a little more.
  static let readSize = 32 << 10
  /// Plaintext handed out at once: a record's worth.
  static let plainSize = 16 << 10

  private let inner: any ByteStream
  private let host: RouteHost
  /// The library's state for the connection holds on to it.
  private let trust: TLSTrust
  private let client: OpaquePointer
  private let state = Mutex(State())
  private let sender = DispatchQueue(label: "Swirl.route.tls", qos: .utility)

  private init(inner: any ByteStream, host: RouteHost, trust: TLSTrust, client: OpaquePointer) {
    self.inner = inner
    self.host = host
    self.trust = trust
    self.client = client
  }

  // Nothing else holds it any more, so nothing else touches the library's state now.
  deinit { swirl_client_free(client) }

  /// TLS with `host` over `inner`, which leads to it already, or to the proxy that it is. The handshake has no clock of its own:
  /// the caller gives it one (`withDeadline`), and closes `inner` when this throws. Throws a `TLSProblem`, or what `inner` threw,
  /// such as `RouteError.closed` when the other side hung up.
  static func client(over inner: any ByteStream, host: RouteHost, trust: TLSTrust? = TLSTrust.system) async throws -> TLSStream {
    guard let trust, trust.count > 0 else { throw TLSProblem.noAuthorities }
    let client: OpaquePointer? =
      switch host {
      case .name(let name): swirl_client_new(trust.pointer, name, nil, 0)
      case .address(let address): address.bytes.withUnsafeBufferPointer { swirl_client_new(trust.pointer, nil, $0.baseAddress, $0.count) }
      }
    guard let client else { throw TLSProblem.failed(host.description, lastError()) }
    let stream = TLSStream(inner: inner, host: host, trust: trust, client: client)
    try await stream.handshake()
    return stream
  }

  var remoteAddress: NumericAddress? { inner.remoteAddress }

  private func handshake() async throws {
    while true {
      let (progress, output, words): (Int32, Data, String) = state.withLock { state in
        let progress = swirl_client_handshake(client)
        let words = progress < 0 ? Self.lastError() : ""
        if progress == 1 {
          state.isOpen = true
          state.records.handshakeEnded()
        }
        return (progress, Self.output(of: client), words)
      }
      // What the library answers goes out first, its alert too when it gives up.
      if !output.isEmpty {
        if progress < 0 { inner.enqueue(output) { _ in } } else { try await inner.send(output) }
      }
      if progress == 1 { return }
      if progress < 0 { throw failure(words) }
      try feed(try await inner.receive(upTo: Self.readSize))
    }
  }

  /// Why the handshake failed, in words.
  private func failure(_ words: String) -> TLSProblem {
    state.withLock { state in
      let refusal = swirl_client_refusal(client)
      var text = [CChar](repeating: 0, count: 256)
      let capacity = text.count
      swirl_client_refusal_text(refusal, &text, capacity)
      return TLSProblem.handshake(host: host.description, records: state.records, refusal: refusal, refusalText: Self.string(text), words: words)
    }
  }

  /// Bytes from the connection, looked at first and then given to the library.
  private func feed(_ data: Data) throws {
    guard !data.isEmpty else { return }
    try state.withLock { state in
      guard !state.isClosed else { throw RouteError.closed }
      do {
        try state.records.check(data)
      } catch let problem as TLSRecords.Problem {
        if state.isOpen { throw RouteError.failed(problem.words) }
        throw problem.problem(with: host.description)
      }
      let fed = data.withUnsafeBytes { swirl_client_feed(client, $0.baseAddress!.assumingMemoryBound(to: UInt8.self), $0.count) }
      guard fed == 1 else { throw RouteError.failed("TLS") }
    }
  }

  func receive(exactly count: Int) async throws -> Data {
    guard count > 0 else { return Data() }
    var collected = Data()
    while collected.count < count { collected += try await receive(upTo: count - collected.count) }
    return collected
  }

  func receive(upTo maximum: Int) async throws -> Data {
    while true {
      if let plain = try decrypt(maximum) { return plain }
      try feed(try await inner.receive(upTo: Self.readSize))
    }
  }

  /// What the library can decrypt now, at most `maximum` bytes, or nil when more has to come from the connection first.
  private func decrypt(_ maximum: Int) throws -> Data? {
    let (count, plain, answers, words): (Int, Data, Bool, String) = state.withLock { state in
      guard state.isOpen, !state.isClosed else { return (-3, Data(), false, "") }
      var buffer = [UInt8](repeating: 0, count: min(max(maximum, 1), Self.plainSize))
      let capacity = buffer.count
      let count = swirl_client_read(client, &buffer, capacity)
      let words = count < -1 ? Self.lastError() : ""
      return (count, count > 0 ? Data(buffer[..<count]) : Data(), swirl_client_output_pending(client) > 0, words)
    }
    // Reading can make the library answer, such as with a new key that the server asked for.
    if answers { sendWhatWaits() }
    switch count {
    case 1...: return plain
    case 0: return nil
    // The server's close_notify, or closed here.
    case -1, -3: throw RouteError.closed
    default: throw RouteError.failed(words)
    }
  }

  func enqueue(_ data: Data, completion: @escaping @Sendable ((any Error)?) -> Void) {
    sender.async { [self] in
      let sealed: Result<Data, RouteError> = state.withLock { state in
        guard state.isOpen, !state.isClosed else { return .failure(.closed) }
        if !data.isEmpty {
          let written = data.withUnsafeBytes { swirl_client_write(client, $0.baseAddress!.assumingMemoryBound(to: UInt8.self), $0.count) }
          guard written == data.count else { return .failure(.failed(Self.lastError())) }
        }
        return .success(Self.output(of: client))
      }
      // Outside the lock: `inner` may call back at once, and whoever waits may close this then.
      switch sealed {
      case .success(let bytes) where bytes.isEmpty: completion(nil)
      case .success(let bytes): inner.enqueue(bytes, completion: completion)
      case .failure(let error): completion(error)
      }
    }
  }

  private func sendWhatWaits() {
    sender.async { [self] in
      let bytes = state.withLock { state in state.isClosed ? Data() : Self.output(of: client) }
      if !bytes.isEmpty { inner.enqueue(bytes) { _ in } }
    }
  }

  func close() {
    let goodbye: Data? = state.withLock { state in
      guard !state.isClosed else { return nil }
      state.isClosed = true
      guard state.isOpen else { return Data() }
      swirl_client_close(client)
      return Self.output(of: client)
    }
    guard let goodbye else { return }
    if !goodbye.isEmpty { inner.enqueue(goodbye) { _ in } }
    inner.close()
  }

  /// Everything the library wrote for the network so far.
  private static func output(of client: OpaquePointer) -> Data {
    var data = Data()
    var pending = swirl_client_output_pending(client)
    while pending > 0 {
      var chunk = [UInt8](repeating: 0, count: min(pending, 64 << 10))
      let capacity = chunk.count
      let count = swirl_client_take_output(client, &chunk, capacity)
      guard count > 0 else { break }
      data.append(contentsOf: chunk[..<count])
      pending = swirl_client_output_pending(client)
    }
    return data
  }

  /// What the library said last on this thread.
  static func lastError() -> String {
    var text = [CChar](repeating: 0, count: 256)
    let capacity = text.count
    swirl_client_last_error(&text, capacity)
    return string(text)
  }

  private static func string(_ text: [CChar]) -> String {
    guard text.contains(0) else { return "" }
    return text.withUnsafeBufferPointer { String(cString: $0.baseAddress!) }
  }
}
#endif
