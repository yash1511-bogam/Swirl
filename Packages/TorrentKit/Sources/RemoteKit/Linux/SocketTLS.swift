#if os(Linux)
import COpenSSL
import Crypto
import Foundation
import CLinux
import Glibc
import Synchronization

/// Why TLS or a socket couldn't be set up on Linux, in words for the owner's log, which never name the other side.
public struct SocketFailure: Error, Sendable, CustomStringConvertible {
  public let description: String

  init(_ what: String, code: Int32? = nil) {
    description = code.map { "\(what): \(String(cString: strerror($0)))" } ?? what
  }

  /// What OpenSSL said last on this thread.
  static func tls(_ what: String) -> SocketFailure {
    var text = [CChar](repeating: 0, count: 256)
    let capacity = text.count
    swirl_tls_last_error(&text, capacity)
    return SocketFailure("\(what): \(Self.text(text))")
  }

  /// A C string in a buffer, up to its first zero.
  static func text(_ buffer: [CChar]) -> String {
    String(decoding: buffer.prefix { $0 != 0 }.map { UInt8(bitPattern: $0) }, as: UTF8.self)
  }
}

/// This side's key and certificate for TLS on Linux, in OpenSSL's contexts: one for listening, one for connecting. The key is a
/// `SoftwareKey`, which Swirl Server keeps sealed with its other secrets; the certificate is made anew at each start, since only
/// the key is pinned (Docs/REMOTE.md, "TLS").
public final class SocketIdentity: @unchecked Sendable {
  /// The SHA-256 of its SubjectPublicKeyInfo, which the other side pins.
  public let key: Data
  // OpenSSL lets every thread use a context once it's made, and these are never changed after.
  let server: OpaquePointer
  let client: OpaquePointer

  public init(_ key: SoftwareKey, now: Date = Date()) throws {
    let certificate = try key.certificate(now: now)
    let pkcs8 = try P256.Signing.PrivateKey(rawRepresentation: key.rawRepresentation).derRepresentation
    let name = Data(RemoteProtocol.applicationProtocol.utf8)
    let protocols = Data([UInt8(name.count)]) + name
    let server = try Self.context(isServer: true, certificate: certificate, key: pkcs8, protocols: protocols, peerRequired: true)
    do {
      client = try Self.context(isServer: false, certificate: certificate, key: pkcs8, protocols: protocols, peerRequired: true)
    } catch {
      swirl_tls_context_free(server)
      throw error
    }
    self.server = server
    self.key = key.fingerprint
  }

  deinit {
    swirl_tls_context_free(server)
    swirl_tls_context_free(client)
  }

  /// A context of OpenSSL's, also for other protocols on Swirl Server, such as a web page's (then without a client's certificate).
  static func context(isServer: Bool, certificate: Data, key: Data, protocols: Data, peerRequired: Bool) throws -> OpaquePointer {
    guard !certificate.isEmpty, !key.isEmpty, !protocols.isEmpty else { throw SocketFailure("TLS: an empty certificate, key or protocol") }
    var error = [CChar](repeating: 0, count: 256)
    let capacity = error.count
    let made = certificate.withUnsafeBytes { certificate in
      key.withUnsafeBytes { key in
        protocols.withUnsafeBytes { protocols in
          swirl_tls_context_new(
            isServer ? 1 : 0, certificate.baseAddress!.assumingMemoryBound(to: UInt8.self), certificate.count,
            key.baseAddress!.assumingMemoryBound(to: UInt8.self), key.count, protocols.baseAddress!.assumingMemoryBound(to: UInt8.self),
            protocols.count, peerRequired ? 1 : 0, &error, capacity)
        }
      }
    }
    guard let made else { throw SocketFailure("TLS: \(SocketFailure.text(error))") }
    return made
  }
}

/// What the handshake asks about the other side's key, from OpenSSL's callback on the connection's queue.
final class PeerCheck: Sendable {
  private let decides: @Sendable (Data?) -> Bool
  /// The fingerprint of the key the other side showed, to tell a server with another key from one that can't be reached.
  let seen = Shared<Data?>(nil)

  /// - Parameter decides: Gets the key's fingerprint, or nil for a key that isn't P-256.
  init(_ decides: @escaping @Sendable (Data?) -> Bool) { self.decides = decides }

  func decide(_ subjectPublicKeyInfo: Data) -> Bool {
    let fingerprint = PeerKey.fingerprint(ofSubjectPublicKeyInfo: subjectPublicKeyInfo)
    seen.withLock { $0 = fingerprint }
    return decides(fingerprint)
  }
}

/// Bytes in order, taken from the front without moving the rest every time.
struct ByteQueue {
  private var storage: [UInt8] = []
  private var start = 0

  var count: Int { storage.count - start }
  var isEmpty: Bool { start == storage.count }

  mutating func append(_ bytes: UnsafeRawBufferPointer) { storage.append(contentsOf: bytes) }

  mutating func take(_ maximum: Int) -> Data {
    let length = min(max(maximum, 1), count)
    let taken = Data(storage[start..<start + length])
    drop(length)
    return taken
  }

  mutating func drop(_ length: Int) {
    start += min(length, count)
    if start == storage.count {
      storage.removeAll(keepingCapacity: storage.capacity <= 256 << 10)
      start = 0
    } else if start >= 64 << 10, start >= storage.count / 2 {
      storage.removeFirst(start)
      start = 0
    }
  }

  func withFront<Result>(_ body: (UnsafeRawBufferPointer) -> Result) -> Result {
    storage.withUnsafeBytes { body(UnsafeRawBufferPointer(rebasing: $0[start...])) }
  }

  mutating func removeAll() {
    storage = []
    start = 0
  }
}

/// A descriptor that's closed once every dispatch source on it has finished, so that its number can't belong to something
/// else while one still watches it.
final class SocketDescriptor: Sendable {
  let value: Int32
  private let sources: Mutex<Int>

  init(_ value: Int32, sources: Int) {
    self.value = value
    self.sources = Mutex(sources)
  }

  func sourceEnded() {
    if sources.withLock({ count in
      count -= 1
      return count == 0
    }) {
      close(value)
    }
  }
}

/// One TCP connection with TLS over it. Everything happens on its own queue: OpenSSL's state for the connection is only ever
/// touched there, the socket never blocks, and the system says when it can be read or written. What arrives waits until it's
/// taken, up to `inboundLimit`; then the socket isn't read until there's room again, so a fast sender can't fill the memory.
final class TLSSocket: @unchecked Sendable {
  private enum Phase {
    case handshake, open, closing, closed
  }

  /// Plaintext that came in and wasn't taken yet.
  static let inboundLimit = 1 << 20
  /// What waits to go out. RemoteServer ends a connection at 8 MB already; this is for anything else.
  static let outboundLimit = 64 << 20

  // Everything below `queue` is only used on it.
  private let queue: DispatchQueue
  private let descriptor: SocketDescriptor
  private let tls: OpaquePointer
  /// Who judges the other side's key; nil where there's no key to judge, as for a browser.
  private let check: PeerCheck?
  /// The protocol both have to agree on with ALPN.
  private let protocolName: String
  private let reader: any DispatchSourceRead
  private let writer: any DispatchSourceWrite
  private let unsent = Mutex(0)
  private var isReading = false
  private var isWriting = false
  private var isStarted = false
  private var phase = Phase.handshake
  private var handshakeWaiter: CheckedContinuation<(peer: Data, binding: Data), any Error>?
  private var deadline: DispatchWorkItem?
  private var inbound = ByteQueue()
  private var outbound = ByteQueue()
  private var waiting: (continuation: CheckedContinuation<Data, any Error>, maximum: Int)?
  /// Nothing more comes in: the other side said goodbye or closed, or the connection failed.
  private var isInputOver = false
  private var isShutDown = false
  private var scratch = [UInt8](repeating: 0, count: 64 << 10)

  /// Takes the descriptor, non-blocking and connected, which it closes when it's done. Throws without taking it.
  /// - Parameters:
  ///   - context: Which side and what it shows: `SocketIdentity.server` or `.client`, or a web page's.
  ///   - check: Judges the other side's key, which then has to be one; nil for a server that asks for none.
  init(descriptor: Int32, context: OpaquePointer, check: PeerCheck?, protocolName: String = RemoteProtocol.applicationProtocol) throws {
    let made =
      if let check {
        swirl_tls_new(context, { pointer, key, length in TLSSocket.decide(pointer, key, length) }, Unmanaged.passUnretained(check).toOpaque())
      } else {
        swirl_tls_new(context, nil, nil)
      }
    guard let made else { throw SocketFailure.tls("TLS") }
    tls = made
    self.check = check
    self.protocolName = protocolName
    let owned = SocketDescriptor(descriptor, sources: 2)
    self.descriptor = owned
    let queue = DispatchQueue(label: "Swirl.remote.tls", qos: .utility)
    self.queue = queue
    reader = DispatchSource.makeReadSource(fileDescriptor: descriptor, queue: queue)
    writer = DispatchSource.makeWriteSource(fileDescriptor: descriptor, queue: queue)
    reader.setEventHandler { [weak self] in self?.readable() }
    writer.setEventHandler { [weak self] in self?.writeOut() }
    reader.setCancelHandler { owned.sourceEnded() }
    writer.setCancelHandler { owned.sourceEnded() }
  }

  deinit {
    // Nothing else holds it any more, so nothing else touches its state now.
    stopSources()
    swirl_tls_free(tls)
  }

  /// The C callback: its context is the connection's `PeerCheck`, which lives as long as the connection.
  private static func decide(_ context: UnsafeMutableRawPointer?, _ key: UnsafePointer<UInt8>, _ length: Int) -> Int32 {
    guard let context, length > 0, length <= 1_024 else { return 0 }
    let check = Unmanaged<PeerCheck>.fromOpaque(context).takeUnretainedValue()
    return check.decide(Data(bytes: key, count: length)) ? 1 : 0
  }

  var pendingBytes: Int { unsent.withLock { $0 } }

  // MARK: Handshake

  /// Runs the handshake within `time`: the fingerprint of the other side's key and the 32 bytes of the TLS exporter.
  func handshake(within time: Duration) async throws -> (peer: Data, binding: Data) {
    try await withTaskCancellationHandler {
      try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<(peer: Data, binding: Data), any Error>) in
        queue.async { [self] in
          guard phase == .handshake, !isStarted else { return continuation.resume(throwing: RemoteError.closed) }
          isStarted = true
          handshakeWaiter = continuation
          let expiry = DispatchWorkItem { [weak self] in self?.fail(RemoteError.timedOut) }
          deadline = expiry
          queue.asyncAfter(deadline: .now() + time.timeInterval, execute: expiry)
          reader.resume()
          isReading = true
          writer.resume()
          isWriting = true
          // A client speaks first.
          advance()
        }
      }
    } onCancel: {
      close()
    }
  }

  /// Takes the handshake as far as the bytes so far allow, then reads what came with it.
  private func advance() {
    guard phase == .handshake else { return }
    let result = swirl_tls_handshake(tls)
    flush()
    if result < 0 { return fail(SocketFailure.tls("TLS handshake")) }
    guard result == 1 else { return }
    guard swirl_tls_check(tls, protocolName) == 1 else { return fail(RemoteError.invalidMessage) }
    var key = [UInt8](repeating: 0, count: 1_024)
    let capacity = key.count
    let length = swirl_tls_peer_key(tls, &key, capacity)
    var binding = [UInt8](repeating: 0, count: 32)
    let exported = swirl_tls_export(tls, RemoteProtocol.exporterLabel, &binding, 32)
    // Where a key was asked for, the handshake only gets here with one that's accepted.
    let peer = length > 0 ? PeerKey.fingerprint(ofSubjectPublicKeyInfo: Data(key[..<length])) : nil
    guard check == nil || peer != nil, exported == 1 else { return fail(RemoteError.invalidMessage) }
    phase = .open
    deadline?.cancel()
    deadline = nil
    let opened = handshakeWaiter
    handshakeWaiter = nil
    opened?.resume(returning: (peer ?? Data(), Data(binding)))
    readPlaintext()
  }

  // MARK: Reading

  private func readable() {
    while phase != .closed {
      let count = scratch.withUnsafeMutableBytes { Glibc.read(descriptor.value, $0.baseAddress, $0.count) }
      if count > 0 {
        let fed = scratch.withUnsafeBytes { swirl_tls_feed(tls, $0.baseAddress!.assumingMemoryBound(to: UInt8.self), count) }
        guard fed == 1 else { return fail(RemoteError.invalidMessage) }
        if phase == .handshake { advance() } else { readPlaintext() }
        if inbound.count >= Self.inboundLimit { return pauseReading() }
        continue
      }
      if count == 0 { return inputEnded() }
      let code = errno
      if code == EINTR { continue }
      if code == EAGAIN || code == EWOULDBLOCK { return }
      return fail(RemoteError.closed)
    }
  }

  /// Everything OpenSSL can decrypt now, into `inbound`, up to its limit. A goodbye that's on its way out answers nothing.
  private func readPlaintext() {
    while phase == .open || phase == .closing, inbound.count < Self.inboundLimit {
      let count = scratch.withUnsafeMutableBytes { swirl_tls_read(tls, $0.baseAddress!.assumingMemoryBound(to: UInt8.self), 16 << 10) }
      if count > 0 {
        if phase == .open { scratch.withUnsafeBytes { inbound.append(UnsafeRawBufferPointer(rebasing: $0[..<count])) } }
        continue
      }
      if count == -1 { isInputOver = true }
      if count < -1 { return fail(RemoteError.invalidMessage) }
      break
    }
    // Reading can make OpenSSL answer, such as a new key that the other side asked for.
    flush()
    deliver()
    if isInputOver, phase == .closing { teardown() }
  }

  private func inputEnded() {
    isInputOver = true
    switch phase {
    case .handshake: fail(RemoteError.closed)
    case .closing: teardown()
    case .open:
      pauseReading()
      deliver()
    case .closed: break
    }
  }

  private func deliver() {
    guard let waiting else { return }
    if !inbound.isEmpty {
      self.waiting = nil
      waiting.continuation.resume(returning: inbound.take(waiting.maximum))
      if inbound.count < Self.inboundLimit / 2, !isInputOver { resumeReading() }
    } else if isInputOver || phase != .open {
      self.waiting = nil
      waiting.continuation.resume(throwing: RemoteError.closed)
    }
  }

  func receive(maximum: Int) async throws -> Data {
    try await withTaskCancellationHandler {
      try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Data, any Error>) in
        queue.async { [self] in
          // What came before the end is still given out.
          if !inbound.isEmpty {
            continuation.resume(returning: inbound.take(maximum))
            if inbound.count < Self.inboundLimit / 2, !isInputOver, phase == .open { resumeReading() }
          } else if waiting != nil || isInputOver || phase != .open {
            continuation.resume(throwing: RemoteError.closed)
          } else {
            waiting = (continuation, maximum)
          }
        }
      }
    } onCancel: {
      close()
    }
  }

  private func pauseReading() {
    guard isReading, phase != .closed else { return }
    reader.suspend()
    isReading = false
  }

  private func resumeReading() {
    guard !isReading, phase == .open else { return }
    reader.resume()
    isReading = true
  }

  // MARK: Writing

  func send(_ bytes: Data) {
    guard !bytes.isEmpty else { return }
    let total = unsent.withLock { count in
      count += bytes.count
      return count
    }
    // A link that can't take them closes itself.
    guard total <= Self.outboundLimit else { return close() }
    queue.async { [self] in
      unsent.withLock { $0 -= bytes.count }
      guard phase == .open else { return }
      let written = bytes.withUnsafeBytes { swirl_tls_write(tls, $0.baseAddress!.assumingMemoryBound(to: UInt8.self), bytes.count) }
      guard written == bytes.count else { return fail(RemoteError.closed) }
      flush()
    }
  }

  /// What OpenSSL made for the network goes into `outbound`, and as much as the socket takes goes out.
  private func flush() {
    while phase != .closed, swirl_tls_output_pending(tls) > 0 {
      let count = scratch.withUnsafeMutableBytes { swirl_tls_take_output(tls, $0.baseAddress!.assumingMemoryBound(to: UInt8.self), $0.count) }
      guard count > 0 else { break }
      scratch.withUnsafeBytes { outbound.append(UnsafeRawBufferPointer(rebasing: $0[..<count])) }
      unsent.withLock { $0 += count }
    }
    writeOut()
  }

  private func writeOut() {
    while phase != .closed, !outbound.isEmpty {
      let count = outbound.withFront { Glibc.send(descriptor.value, $0.baseAddress, $0.count, Int32(MSG_NOSIGNAL)) }
      if count > 0 {
        outbound.drop(count)
        unsent.withLock { $0 = max($0 - count, 0) }
        continue
      }
      let code = errno
      if count < 0, code == EINTR { continue }
      if count < 0, code == EAGAIN || code == EWOULDBLOCK {
        startWriting()
        return
      }
      return fail(RemoteError.closed)
    }
    stopWriting()
    // Once the goodbye is out, the other side is told that nothing more comes, and its own end is waited for.
    if phase == .closing, outbound.isEmpty, !isShutDown {
      isShutDown = true
      shutdown(descriptor.value, Int32(SHUT_WR))
    }
  }

  private func startWriting() {
    guard !isWriting, phase != .closed else { return }
    writer.resume()
    isWriting = true
  }

  private func stopWriting() {
    guard isWriting, phase != .closed else { return }
    writer.suspend()
    isWriting = false
  }

  // MARK: Ending

  /// Sends the last bytes and a goodbye, then closes, at the latest after a second.
  func finish(with bytes: Data) {
    queue.async { [self] in
      guard phase == .open else { return fail(RemoteError.closed) }
      if !bytes.isEmpty {
        _ = bytes.withUnsafeBytes { swirl_tls_write(tls, $0.baseAddress!.assumingMemoryBound(to: UInt8.self), bytes.count) }
      }
      swirl_tls_close(tls)
      phase = .closing
      // Whoever still waits for something to read won't get more.
      deliver()
      let expiry = DispatchWorkItem { [weak self] in self?.teardown() }
      deadline = expiry
      queue.asyncAfter(deadline: .now() + 1, execute: expiry)
      resumeReadingForEnd()
      flush()
    }
  }

  /// Reading goes on while closing, only to see the other side's end.
  private func resumeReadingForEnd() {
    guard !isReading else { return }
    reader.resume()
    isReading = true
  }

  /// Ends at once, with a goodbye if one can still go out.
  func close() {
    queue.async { [self] in
      guard phase != .closed else { return }
      if phase == .open {
        swirl_tls_close(tls)
        flush()
      }
      fail(RemoteError.closed)
    }
  }

  private func fail(_ error: any Error) {
    guard phase != .closed else { return }
    isInputOver = true
    let waitingHandshake = handshakeWaiter
    handshakeWaiter = nil
    teardown()
    waitingHandshake?.resume(throwing: error)
  }

  private func teardown() {
    guard phase != .closed else { return }
    phase = .closed
    deadline?.cancel()
    deadline = nil
    stopSources()
    outbound.removeAll()
    unsent.withLock { $0 = 0 }
    if let waiting {
      self.waiting = nil
      // What came in before is still there for the next `receive`.
      if inbound.isEmpty {
        waiting.continuation.resume(throwing: RemoteError.closed)
      } else {
        waiting.continuation.resume(returning: inbound.take(waiting.maximum))
      }
    }
    if let handshakeWaiter {
      self.handshakeWaiter = nil
      handshakeWaiter.resume(throwing: RemoteError.closed)
    }
  }

  /// A suspended source only finishes its cancellation once it runs again, and has to before it's let go.
  private func stopSources() {
    if !reader.isCancelled {
      reader.cancel()
      if !isReading { reader.resume() }
      isReading = true
    }
    if !writer.isCancelled {
      writer.cancel()
      if !isWriting { writer.resume() }
      isWriting = true
    }
  }
}

/// TLS on Swirl Server for a web page (Docs/REMOTE.md, "The web page"): TLS 1.3 only, without tickets or resumption, and without a
/// certificate of the browser's, which has none. The certificate is the owner's, from PEM files, or the server's own self-signed one,
/// which browsers warn about.
public final class SocketWebContext: @unchecked Sendable {
  // Never changed after it's made, which OpenSSL allows every thread to use.
  let pointer: OpaquePointer
  let protocolName: String

  /// - Parameters:
  ///   - certificateChainFile: The path of a PEM file with the certificate and those that vouch for it, first the server's own.
  ///   - keyFile: The path of a PEM file with its private key.
  public init(certificateChainFile: String, keyFile: String, protocolName: String = "http/1.1") throws {
    let name = Data(protocolName.utf8)
    guard !name.isEmpty, name.count < 256 else { throw SocketFailure("TLS: an unusable protocol name") }
    var error = [CChar](repeating: 0, count: 256)
    let capacity = error.count
    let protocols = Data([UInt8(name.count)]) + name
    let made = protocols.withUnsafeBytes {
      swirl_tls_context_from_files(certificateChainFile, keyFile, $0.baseAddress!.assumingMemoryBound(to: UInt8.self), $0.count, &error, capacity)
    }
    guard let made else { throw SocketFailure("TLS: \(SocketFailure.text(error))") }
    pointer = made
    self.protocolName = protocolName
  }

  /// With the server's own key and a certificate made for it now.
  public init(selfSigned key: SoftwareKey, protocolName: String = "http/1.1", now: Date = Date()) throws {
    let name = Data(protocolName.utf8)
    guard !name.isEmpty, name.count < 256 else { throw SocketFailure("TLS: an unusable protocol name") }
    let pkcs8 = try P256.Signing.PrivateKey(rawRepresentation: key.rawRepresentation).derRepresentation
    pointer = try SocketIdentity.context(
      isServer: true, certificate: try key.certificate(now: now), key: pkcs8, protocols: Data([UInt8(name.count)]) + name, peerRequired: false)
    self.protocolName = protocolName
  }

  deinit { swirl_tls_context_free(pointer) }
}

/// One TLS connection without RemoteKit's frames, such as a browser's HTTP and WebSocket.
public final class SocketStream: Sendable {
  /// Where the other side is, for limits. Never written to a log.
  public let address: RemoteAddress?
  private let socket: TLSSocket

  init(_ socket: TLSSocket, address: RemoteAddress?) {
    self.socket = socket
    self.address = address
  }

  /// Queues bytes, in order. One that can't take them, past 64 MB, closes itself.
  public func send(_ bytes: Data) { socket.send(bytes) }
  public var pendingBytes: Int { socket.pendingBytes }
  /// The next bytes, between 1 and `maximum`. Throws once the connection is over.
  public func receive(maximum: Int) async throws -> Data { try await socket.receive(maximum: maximum) }
  public func close() { socket.close() }
  /// Sends the last bytes and a goodbye, then closes, at the latest after a second.
  public func finish(with bytes: Data) { socket.finish(with: bytes) }
}

/// A TLS connection on Linux as RemoteKit's link.
final class SocketLink: RemoteLink {
  let facts: LinkFacts
  private let socket: TLSSocket

  init(_ socket: TLSSocket, facts: LinkFacts) {
    self.socket = socket
    self.facts = facts
  }

  var provesKey: Bool { true }
  func send(_ bytes: Data) { socket.send(bytes) }
  var pendingBytes: Int { socket.pendingBytes }
  func receive(maximum: Int) async throws -> Data { try await socket.receive(maximum: maximum) }
  func close() { socket.close() }
  func finish(with bytes: Data) { socket.finish(with: bytes) }
}
#endif
