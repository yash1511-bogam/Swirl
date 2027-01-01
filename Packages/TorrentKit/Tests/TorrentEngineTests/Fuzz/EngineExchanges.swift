import Foundation
import Network
import SQLite3
import Synchronization
@testable import TorrentCore
@testable import TorrentEngine

extension EngineFuzz {
  // MARK: Message Stream Encryption

  /// Both ends of a connection in memory. The engine gets a `PeerChannel`; the input plays the other end.
  final class FuzzPipe: PeerChannel {
    private struct Side {
      var buffer = Data()
      var waiter: (count: Int, isExact: Bool, continuation: CheckedContinuation<Data, any Error>)?
      var isClosed = false

      mutating func serve(_ count: Int, isExact: Bool) -> Data? {
        guard isExact ? buffer.count >= count : !buffer.isEmpty else { return nil }
        let taken = Data(buffer.prefix(count))
        buffer = Data(buffer.dropFirst(taken.count))
        return taken
      }
    }
    private struct State {
      var toEngine = Side()
      var fromEngine = Side()
    }
    private let state = Mutex(State())

    var kind: PeerChannelKind { .tcp }
    var remoteAddress: PeerAddress? { PeerAddress(host: "127.0.0.1", port: 6881) }
    var localAddress: PeerAddress? { PeerAddress(host: "127.0.0.1", port: 51413) }

    func open(timeout: Duration) async throws {}
    func receive(exactly count: Int) async throws -> Data { try await take(\.toEngine, count, isExact: true) }
    func receive(upTo maximum: Int) async throws -> Data { try await take(\.toEngine, maximum, isExact: false) }
    func enqueue(_ data: Data, completion: @escaping @Sendable ((any Error)?) -> Void) {
      completion(put(\.fromEngine, data) ? nil : ChannelError.closed)
    }
    func close() {
      end(\.toEngine)
      end(\.fromEngine)
    }

    /// The other end: what it sends to the engine, and what it reads from it.
    func feed(_ data: Data) { _ = put(\.toEngine, data) }
    func endFeeding() { end(\.toEngine) }
    func read(exactly count: Int) async -> Data? { try? await take(\.fromEngine, count, isExact: true) }
    func read(upTo maximum: Int) async -> Data? { try? await take(\.fromEngine, maximum, isExact: false) }
    /// Everything the engine sent that wasn't read yet.
    func drain() -> Data { state.withLock { s in defer { s.fromEngine.buffer = Data() }; return s.fromEngine.buffer } }
    /// Whether the engine waits for bytes that aren't there. It never gets them unless the other end sends more.
    var isStarving: Bool { state.withLock { $0.toEngine.waiter != nil } }

    private func take(_ side: WritableKeyPath<State, Side>, _ count: Int, isExact: Bool) async throws -> Data {
      guard count > 0 else { return Data() }
      return try await withCheckedThrowingContinuation { continuation in
        let ready: Result<Data, any Error>? = state.withLock { s in
          if let data = s[keyPath: side].serve(count, isExact: isExact) { return .success(data) }
          if s[keyPath: side].isClosed || s[keyPath: side].waiter != nil { return .failure(ChannelError.closed) }
          s[keyPath: side].waiter = (count, isExact, continuation)
          return nil
        }
        if let ready { continuation.resume(with: ready) }
      }
    }

    private func put(_ side: WritableKeyPath<State, Side>, _ data: Data) -> Bool {
      let (isOpen, woken) = state.withLock { s -> (Bool, (CheckedContinuation<Data, any Error>, Data)?) in
        guard !s[keyPath: side].isClosed else { return (false, nil) }
        s[keyPath: side].buffer += data
        guard let waiter = s[keyPath: side].waiter, let ready = s[keyPath: side].serve(waiter.count, isExact: waiter.isExact) else { return (true, nil) }
        s[keyPath: side].waiter = nil
        return (true, (waiter.continuation, ready))
      }
      woken.map { $0.0.resume(returning: $0.1) }
      return isOpen
    }

    private func end(_ side: WritableKeyPath<State, Side>) {
      let waiter = state.withLock { s -> CheckedContinuation<Data, any Error>? in
        s[keyPath: side].isClosed = true
        defer { s[keyPath: side].waiter = nil }
        return s[keyPath: side].waiter?.continuation
      }
      waiter?.resume(throwing: ChannelError.closed)
    }
  }

  private static func sha1(_ parts: Data...) -> Data { Hashing.sha1(parts.reduce(Data(), +)) }
  private static func xor(_ a: Data, _ b: Data) -> Data { Data(zip(a, b).map { $0 ^ $1 }) }

  /// Keys the engine has to refuse, worked out here rather than asked of it: 0, 1, p − 1, and p or more.
  private static func isDegenerate(_ key: Data) -> Bool {
    let value = [UInt8](key), prime = [UInt8](MSE.prime)
    guard value.count == prime.count, value.lexicographicallyPrecedes(prime) else { return true }
    // The prime ends in 0x63, so p − 1 needs no borrow.
    var minusOne = prime
    minusOne[minusOne.count - 1] -= 1
    return (value.dropLast().allSatisfy { $0 == 0 } && value[value.count - 1] <= 1) || value == minusOne
  }
  private static func cipher(_ label: String, _ secret: Data, _ skey: Data) -> RC4 {
    var rc4 = RC4(key: sha1(Data(label.utf8), secret, skey))
    rc4.discard(1024)
    return rc4
  }

  /// Waits until the engine is done with a handshake, or waits for bytes that the other end won't send. Then it ends.
  private static func settle<T: Sendable>(_ engine: Task<T, any Error>, _ pipe: FuzzPipe, _ done: Flag) async -> Result<T, any Error> {
    for _ in 0..<5_000 {
      if done.isSet || pipe.isStarving { break }
      try? await Task.sleep(for: .milliseconds(1))
    }
    if !done.isSet { pipe.endFeeding() }
    return await engine.result
  }

  final class Flag: Sendable {
    private let value = Mutex(false)
    var isSet: Bool { value.withLock { $0 } }
    func set() { value.withLock { $0 = true } }
  }

  /// Message Stream Encryption, both ways round (the Vuze/µTorrent obfuscation). The input plays the other side, with the
  /// right arithmetic but whatever it likes in every field, and the engine has to take exactly what's right: a correct
  /// handshake always, a wrong one never, and only a method that was offered and that its settings allow.
  static func mse(_ input: Data) async throws {
    var bytes = Bytes(input)
    let setup = bytes.byte()
    let allowsPlaintext = setup & 2 == 0
    let skey = Data(repeating: 0x5A, count: 20)
    if setup & 1 == 0 {
      try await mseAnswering(&bytes, skey: skey, allowsPlaintext: allowsPlaintext)
    } else {
      try await mseStarting(&bytes, skey: skey, allowsPlaintext: allowsPlaintext)
    }
  }

  /// Someone starts an encrypted connection, and the engine answers (`MSE.respond`).
  private static func mseAnswering(_ bytes: inout Bytes, skey: Data, allowsPlaintext: Bool) async throws {
    let flags = bytes.byte()
    let corruptsKey = flags & 0x01 != 0, wrongTorrent = flags & 0x02 != 0, wrongConstant = flags & 0x04 != 0
    let wrongSync = flags & 0x08 != 0, hugePadding = flags & 0x10 != 0
    let provide: UInt32 = [0x02, 0x03, 0x01, 0x00, 0xFFFF_FFFF, bytes.uint32()][Int(bytes.byte()) % 6]
    let padA = hugePadding ? 2_048 + bytes.number(below: 2_048) : bytes.number(below: 513)
    let padC = bytes.byte() % 8 == 0 ? 513 + bytes.number(below: 1_000) : bytes.number(below: 64)
    let iaKind = bytes.byte() % 6
    let privateKey = bytes.bytes(20) + Data(repeating: 7, count: 20)
    let ours = Handshake.ours(infoHash: skey, peerID: Data("-ST1000-fuzzfuzzfuzz".utf8), supportsV2: false).encoded()
    let initial: Data =
      switch iaKind {
      case 0, 1: ours
      case 2: Data()
      case 3: bytes.chunk()
      default: Data(repeating: 0x41, count: 4_097)
      }
    let trailing = bytes.chunk()

    let pipe = FuzzPipe(), done = Flag()
    let lookup: @Sendable (Data) -> Data? = { $0 == sha1(Data("req2".utf8), skey) ? skey : nil }
    let engine = Task {
      defer { done.set() }
      return try await MSE.respond(channel: pipe, firstBytes: Data(), allowPlaintext: allowsPlaintext, lookup: lookup)
    }
    defer {
      pipe.close()
      engine.cancel()
    }
    let xa = Data(privateKey.prefix(20))
    var ya = MSE.modulus.power(Data([2]), xa)
    if corruptsKey { ya[ya.startIndex + Int(xa[xa.startIndex]) % 96] ^= 0x80 }
    let degenerate = isDegenerate(ya)
    pipe.feed(ya + Data(repeating: 0x00, count: padA))
    guard let yb = await pipe.read(exactly: 96) else {
      _ = await settle(engine, pipe, done)
      return
    }
    let secret = MSE.modulus.power(yb, xa)
    let torrent = wrongTorrent ? Data(repeating: 0x33, count: 20) : skey
    var keyA = cipher("keyA", secret, torrent), keyB = cipher("keyB", secret, torrent)
    var plain = wrongConstant ? Data([0, 0, 0, 0, 0, 0, 0, 1]) : MSE.verificationConstant
    plain.appendBE(provide)
    plain.appendBE(UInt16(padC))
    plain.append(Data(repeating: 0x5C, count: padC))
    plain.appendBE(UInt16(truncatingIfNeeded: initial.count))
    plain.append(initial)
    let req1 = wrongSync ? sha1(Data("req1".utf8), secret, Data([1])) : sha1(Data("req1".utf8), secret)
    pipe.feed(req1 + xor(sha1(Data("req2".utf8), torrent), sha1(Data("req3".utf8), secret)) + keyA.process(plain))
    let outcome = await settle(engine, pipe, done)

    let offered = provide & 0x02 != 0 || (provide & 0x01 != 0 && allowsPlaintext)
    var reasons: [String] = []
    if corruptsKey { reasons.append("its key was damaged") }
    if wrongTorrent { reasons.append("it named a torrent that isn't here") }
    if wrongConstant { reasons.append("its verification constant was wrong") }
    if wrongSync { reasons.append("its first hash was wrong") }
    if degenerate { reasons.append("its key was 0, 1, p − 1 or too large") }
    if hugePadding { reasons.append("its padding was \(padA) bytes") }
    if padC > 512 { reasons.append("its second padding was \(padC) bytes") }
    if initial.count > 4_096 { reasons.append("its payload was \(initial.count) bytes") }
    if !offered { reasons.append("it offered \(provide)") }
    switch outcome {
    case .failure(let error):
      if reasons.isEmpty { throw Violation("a correct encrypted handshake was refused: \(error)") }
    case .success(let (transport, found)):
      guard reasons.isEmpty else { throw Violation("an encrypted handshake was taken although \(reasons.joined(separator: ", "))") }
      guard found == skey else { throw Violation("the handshake was taken for another torrent") }
      // Its answer: the constant, the method it chose, and no padding.
      let sent = pipe.drain()
      var probe = keyB
      guard let start = sent.range(of: probe.process(MSE.verificationConstant))?.upperBound, sent.endIndex - start >= 6 else {
        throw Violation("an encrypted handshake was taken without the answer it owes")
      }
      _ = keyB.process(MSE.verificationConstant)
      let answer = keyB.process(Data(sent[start..<start + 6]))
      let select = answer.uint32BE(at: 0)
      guard select == 0x02 || (select == 0x01 && allowsPlaintext) else { throw Violation("the engine chose method \(select)") }
      guard provide & select != 0 else { throw Violation("the engine chose method \(select), which wasn't offered (\(provide))") }
      // What came along arrives first and as it was sent, and then whatever follows, the chosen way.
      if !initial.isEmpty {
        let arrived = try? await transport.read(exactly: initial.count)
        guard arrived == initial else { throw Violation("the payload of the handshake didn't arrive as it was sent") }
      }
      if !trailing.isEmpty {
        let carried = select == 0x02 ? keyA.process(trailing) : trailing
        pipe.feed(carried)
        guard (try? await transport.read(exactly: trailing.count)) == trailing else { throw Violation("what followed the handshake arrived changed") }
      }
    }
  }

  /// The engine starts an encrypted connection (`MSE.initiate`), and the input answers.
  private static func mseStarting(_ bytes: inout Bytes, skey: Data, allowsPlaintext: Bool) async throws {
    let flags = bytes.byte()
    let corruptsKey = flags & 0x01 != 0, wrongConstant = flags & 0x02 != 0, hugePadding = flags & 0x04 != 0
    let select: UInt32 = [0x02, 0x02, 0x01, 0x03, 0x00, bytes.uint32()][Int(bytes.byte()) % 6]
    let padB = hugePadding ? 2_048 + bytes.number(below: 2_048) : bytes.number(below: 513)
    let padD = bytes.byte() % 8 == 0 ? 513 + bytes.number(below: 1_000) : bytes.number(below: 64)
    let privateKey = bytes.bytes(20) + Data(repeating: 9, count: 20)
    let trailing = bytes.chunk()
    let ours = Handshake.ours(infoHash: skey, peerID: Data("-ST1000-enginefuzz12".utf8), supportsV2: true).encoded()

    let pipe = FuzzPipe(), done = Flag()
    let engine = Task {
      defer { done.set() }
      return try await MSE.initiate(channel: pipe, skey: skey, initialPayload: ours, allowPlaintext: allowsPlaintext)
    }
    defer {
      pipe.close()
      engine.cancel()
    }
    guard let ya = await pipe.read(exactly: 96) else { throw Violation("the engine didn't start with its key") }
    let xb = Data(privateKey.prefix(20))
    var yb = MSE.modulus.power(Data([2]), xb)
    if corruptsKey { yb[yb.startIndex + Int(xb[xb.startIndex]) % 96] ^= 0x80 }
    let degenerate = isDegenerate(yb)
    pipe.feed(yb + Data(repeating: 0x00, count: padB))
    let secret = MSE.modulus.power(ya, xb)
    var keyA = cipher("keyA", secret, skey), keyB = cipher("keyB", secret, skey)

    // Its first hash, after its padding, then the torrent it means and what it offers. It sends them at once and then
    // waits for the answer, so everything is there once it waits.
    let req1 = sha1(Data("req1".utf8), secret)
    var received = Data()
    for _ in 0..<5_000 {
      let isWaiting = done.isSet || pipe.isStarving
      received += pipe.drain()
      if received.range(of: req1) != nil || isWaiting || received.count > 8_192 { break }
      try? await Task.sleep(for: .milliseconds(1))
    }
    guard let found = received.range(of: req1) else {
      if !corruptsKey, !degenerate { throw Violation("the engine's handshake didn't carry its first hash") }
      _ = await settle(engine, pipe, done)
      return
    }
    let after = Data(received[found.upperBound...])
    guard after.count >= 20 + 16 + ours.count else { throw Violation("the engine's handshake ended early") }
    guard Data(after.prefix(20)) == xor(sha1(Data("req2".utf8), skey), sha1(Data("req3".utf8), secret)) else {
      throw Violation("the engine named its torrent wrongly")
    }
    let plain = keyA.process(Data(after.dropFirst(20).prefix(16 + ours.count)))
    guard plain.prefix(8) == MSE.verificationConstant else { throw Violation("the engine's verification constant was wrong") }
    let offered = plain.uint32BE(at: 8)
    guard offered == (allowsPlaintext ? 0x03 : 0x02) else { throw Violation("the engine offered \(offered), its settings say otherwise") }
    guard plain.uint16BE(at: 12) == 0, Int(plain.uint16BE(at: 14)) == ours.count, Data(plain.dropFirst(16)) == ours else {
      throw Violation("the engine's payload wasn't its handshake")
    }

    var reply = wrongConstant ? Data([1, 0, 0, 0, 0, 0, 0, 0]) : MSE.verificationConstant
    reply.appendBE(select)
    reply.appendBE(UInt16(padD))
    reply.append(Data(repeating: 0x77, count: padD))
    pipe.feed(keyB.process(reply))
    let outcome = await settle(engine, pipe, done)

    var reasons: [String] = []
    if wrongConstant { reasons.append("the answer's constant was wrong") }
    if degenerate { reasons.append("its key was 0, 1, p − 1 or too large") }
    if hugePadding { reasons.append("its padding was \(padB) bytes") }
    if padD > 512 { reasons.append("the answer's padding was \(padD) bytes") }
    if !(select == 0x02 || (select == 0x01 && allowsPlaintext)) { reasons.append("it chose \(select)") }
    switch outcome {
    case .failure(let error):
      if reasons.isEmpty { throw Violation("a correct answer to an encrypted handshake was refused: \(error)") }
    case .success(let transport):
      guard reasons.isEmpty else { throw Violation("an answer to an encrypted handshake was taken although \(reasons.joined(separator: ", "))") }
      guard transport.isEncrypted == (select == 0x02) else { throw Violation("the connection isn't encrypted the way that was chosen") }
      if !trailing.isEmpty {
        pipe.feed(select == 0x02 ? keyB.process(trailing) : trailing)
        guard (try? await transport.read(exactly: trailing.count)) == trailing else { throw Violation("what followed the handshake arrived changed") }
        try? await transport.write(trailing)
        guard let back = await pipe.read(exactly: trailing.count), (select == 0x02 ? keyA.process(back) : back) == trailing else {
          throw Violation("what the engine sent after the handshake was changed")
        }
      }
    }
  }

  static var mseSeeds: [Data] {
    var seeds: [Data] = []
    for setup: UInt8 in [0, 1, 2, 3] {
      seeds.append(Data([setup, 0, 0, 0, 10, 0, 5, 0]) + Data(repeating: 3, count: 20) + Data([4]) + Data("trailing".utf8))
      seeds.append(Data([setup, 0, 2, 1, 0, 0, 0]) + Data(repeating: 4, count: 20))
    }
    seeds.append(Data([0, 0x04, 0, 0, 0, 0, 0, 0]) + Data(repeating: 1, count: 20))
    seeds.append(Data([1, 0x02, 5, 0xFF, 0xFF, 0xFF, 0xFF, 0, 0, 0]) + Data(repeating: 2, count: 20))
    return seeds
  }

  // MARK: Trackers

  /// A server on this Mac's loopback interface that answers every connection the way it's told.
  final class LoopbackServer: @unchecked Sendable {
    let port: UInt16
    private let listener: NWListener

    private init(listener: NWListener, port: UInt16) {
      self.listener = listener
      self.port = port
    }

    /// - Parameter serve: Gets each connection, started, and ends it.
    static func start(_ serve: @escaping @Sendable (NWConnection) -> Void) async throws -> LoopbackServer {
      let parameters = NWParameters.tcp
      parameters.requiredLocalEndpoint = .hostPort(host: .ipv4(.loopback), port: .any)
      let listener = try NWListener(using: parameters)
      listener.newConnectionHandler = { connection in
        connection.start(queue: .global(qos: .utility))
        serve(connection)
      }
      let (ready, continuation) = AsyncStream<UInt16?>.makeStream()
      listener.stateUpdateHandler = { [weak listener] state in
        switch state {
        case .ready: continuation.yield(listener?.port?.rawValue)
        case .failed, .cancelled: continuation.yield(nil)
        default: break
        }
      }
      listener.start(queue: .global(qos: .utility))
      for await port in ready {
        guard let port else { break }
        return LoopbackServer(listener: listener, port: port)
      }
      listener.cancel()
      throw ChannelError.refused("no loopback port")
    }

    func stop() { listener.cancel() }
  }

  static func announceRequest() -> AnnounceRequest {
    AnnounceRequest(
      infoHash: Data(repeating: 1, count: 20), peerID: Data(repeating: 2, count: 20), port: 6881, uploaded: 0, downloaded: 0, left: 1, event: .started,
      numWant: 50, key: 7)
  }

  /// What every tracker's answer that's taken has to be like.
  static func check(_ response: AnnounceResponse) throws {
    guard (60...86_400).contains(response.interval), response.minInterval.map({ (60...86_400).contains($0) }) ?? true else {
      throw Violation("a tracker set the interval to \(response.interval) and \(response.minInterval ?? 0) seconds")
    }
    guard response.peers.allSatisfy(\.isValidPeer) else { throw Violation("a tracker handed out an address that isn't a peer's") }
  }

  /// An HTTP tracker's answer (BEP 3, 23, 7): a status, a shape for the headers, and the body.
  static func httpTracker(_ input: Data) async throws {
    var bytes = Bytes(input)
    let status = [200, 200, 200, 200, 404, 500, 302, 204][Int(bytes.byte()) % 8]
    let shape = bytes.byte()
    let body = bytes.rest()
    var head = "HTTP/1.1 \(status) Fuzz\r\nConnection: close\r\n"
    if shape & 1 == 0 { head += "Content-Length: \(body.count)\r\n" }
    if shape & 2 != 0 { head += "Content-Type: text/plain\r\n" }
    if shape & 4 != 0 { head += "Location: http://127.0.0.1:9/elsewhere\r\n" }
    let answer = Data((head + "\r\n").utf8) + body
    guard
      let server = try? await LoopbackServer.start({ connection in
        connection.receive(minimumIncompleteLength: 1, maximumLength: 16_384) { _, _, _, _ in
          // The short form, which Linux's stand-in for Network.framework has too.
          connection.send(content: answer, completion: .contentProcessed { _ in connection.cancel() })
        }
      })
    else { return }
    defer { server.stop() }
    guard let url = URL(string: "http://127.0.0.1:\(server.port)/announce?passkey=fuzz") else { return }
    guard let response = try? await HTTPTrackerClient(url: url).announce(announceRequest()) else { return }
    try check(response)
  }

  static var httpTrackerSeeds: [Data] {
    let peers = Data([93, 184, 216, 34, 0x1A, 0xE1, 0, 0, 0, 0, 0, 1, 127, 0, 0, 1, 0, 0])
    let six = Data([0x20, 0x01, 0x0D, 0xB8] + [UInt8](repeating: 0, count: 11) + [1, 0x1A, 0xE1])
    return [
      Data([0, 0]) + Data("d8:intervali1800e12:min intervali30e8:completei5e10:incompletei7e5:peers18:".utf8) + peers
        + Data("6:peers618:".utf8) + six + Data("e".utf8),
      Data([1, 0]) + Data("d5:peersld2:ip11:203.0.113.94:porti6881eed2:ip3:::14:porti0eeee".utf8),
      Data([2, 1]) + Data("d14:failure reason11:not allowede".utf8), Data([3, 0]) + Data("d8:intervali-5e15:warning message4:slowe".utf8),
      Data([4, 0]) + Data("not bencode".utf8), Data([6, 4]),
    ]
  }

  private final class SocketBox: Sendable {
    let socket = Mutex<UDPSocket?>(nil)
  }

  private final class Replies: Sendable {
    private let queue: Mutex<[(mode: UInt8, body: Data)]>
    init(_ replies: [(mode: UInt8, body: Data)]) { queue = Mutex(replies) }
    func next() -> (mode: UInt8, body: Data)? { queue.withLock { $0.isEmpty ? nil : $0.removeFirst() } }
  }

  /// A UDP tracker's answers (BEP 15, 41), one for each of the client's datagrams: the right action and transaction with
  /// any body, any action, or any bytes at all. After those that the client may not take, an error ends the exchange at once.
  static func udpTracker(_ input: Data) async throws {
    var bytes = Bytes(input)
    var script: [(mode: UInt8, body: Data)] = []
    while !bytes.isEmpty, script.count < 8 { script.append((bytes.byte(), bytes.chunk())) }
    let replies = Replies(script), box = SocketBox()
    let made = try? UDPSocket(port: 0, queue: DispatchQueue(label: "Swirl.fuzz.tracker")) { data, from in
      // The socket listens on every interface, and only this Mac gets an answer.
      guard data.count >= 16, from.isLoopback, let socket = box.socket.withLock({ $0 }) else { return }
      let action = data.uint32BE(at: 8), transaction = Data(data[data.startIndex + 12..<data.startIndex + 16])
      var end = Data()
      end.appendBE(UInt32(3))
      end.append(transaction)
      end.append(Data("that's all".utf8))
      guard let (mode, body) = replies.next() else {
        socket.send(end, to: from)
        return
      }
      var reply = Data()
      switch mode % 3 {
      case 0:
        reply.appendBE(action)
        reply.append(transaction)
        reply.append(body)
        socket.send(reply, to: from)
      case 1:
        reply.append(body.prefix(4))
        reply.append(Data(count: max(4 - body.count, 0)))
        reply.append(transaction)
        reply.append(body.dropFirst(4))
        socket.send(reply, to: from)
        socket.send(end, to: from)
      default:
        socket.send(body, to: from)
        socket.send(end, to: from)
      }
    }
    guard let socket = made else { return }
    box.socket.withLock { $0 = socket }
    defer { socket.close() }
    guard let client = UDPTrackerClient(url: URL(string: "udp://127.0.0.1:\(socket.localPort)/announce")!) else { return }
    guard let response = try? await client.announce(announceRequest()) else { return }
    try check(response)
  }

  static var udpTrackerSeeds: [Data] {
    var connected = Data(), announced = Data()
    connected.appendBE(UInt64(0x0123_4567_89AB_CDEF))
    for value: UInt32 in [1800, 2, 9] { announced.appendBE(value) }
    announced.append(Data([93, 184, 216, 34, 0x1A, 0xE1, 0, 0, 0, 0, 0, 1]))
    return [
      Data([0]) + Bytes.chunk(connected) + Data([0]) + Bytes.chunk(announced), Data([0]) + Bytes.chunk(connected) + Data([2]) + Bytes.chunk(Data("x".utf8)),
      Data([1]) + Bytes.chunk(Data([0, 0, 0, 3]) + Data("nope".utf8)), Data([0]) + Bytes.chunk(Data([1, 2])),
    ]
  }

  // MARK: DHT

  /// Lets traffic go only to and from this Mac, so that nothing a stranger's answer names is ever contacted.
  struct OnlyThisMac: NetworkPolicy {
    func decide(_ request: NetworkRequest) -> NetworkDecision {
      switch request.target {
      case .port: .direct
      case .address(let address): address.isLoopback ? .direct : .refused("Only this Mac, while fuzzing.")
      case .name: .refused("Only this Mac, while fuzzing.")
      }
    }
  }

  private final class Found: Sendable {
    private let peers = Mutex<[PeerAddress]>([])
    private let tokens = Mutex<[Data]>([])
    func add(_ new: [PeerAddress]) { peers.withLock { $0 += new.prefix(1_000) } }
    var all: [PeerAddress] { peers.withLock { $0 } }
    func note(token: Data) { tokens.withLock { if $0.count < 16 { $0.append(token) } } }
    var lastToken: Data? { tokens.withLock { $0.last } }
  }

  /// The Mainline DHT (BEP 5): a node of Swirl's on the loopback interface, with a node played by the input that answers
  /// its questions and asks some of its own. Only this Mac is ever contacted, whatever addresses the answers name.
  static func dht(_ input: Data) async throws {
    var bytes = Bytes(input)
    let factory = NetworkFactory(policy: OnlyThisMac())
    guard let link = try? UDPMultiplexer(port: 0, family: .ipv4, traffic: .dht, factory: factory) else { return }
    defer { link.close() }
    var answers: [(mode: UInt8, body: Data)] = []
    for _ in 0..<Int(bytes.byte() % 12) { answers.append((bytes.byte(), bytes.chunk())) }
    let replies = Replies(answers), box = SocketBox(), found = Found()
    let ownID = bytes.bytes(20) + Data(repeating: 0xEE, count: 20)
    let made = try? UDPSocket(port: 0, queue: DispatchQueue(label: "Swirl.fuzz.dht")) { data, from in
      guard from.isLoopback, let socket = box.socket.withLock({ $0 }), let message = try? Bencode.decode(data, limits: .message), let transaction = message["t"]?.data
      else { return }
      if message["y"]?.string == "r", let token = message["r"]?["token"]?.data { found.note(token: token) }
      guard message["y"]?.string == "q" else { return }
      let local = socket.localPort
      func proper(_ body: Data) -> Data {
        // Nodes that are all this fake one, under other IDs, so that a search goes on here.
        let nodes = stride(from: 0, to: min(body.count, 160), by: 20).reduce(into: Data()) { nodes, start in
          let id = Data(body.dropFirst(start).prefix(20))
          nodes += id + Data(count: 20 - id.count) + Data([127, 0, 0, 1, UInt8(local >> 8), UInt8(local & 0xFF)])
        }
        let peers: [BencodeValue] = stride(from: 0, to: min(body.count, 60), by: 6).map { .bytes(Data(body.dropFirst($0).prefix(6))) }
        let reply: BencodeValue = [
          "id": .bytes(Data(ownID.prefix(20))), "nodes": .bytes(nodes), "values": .list(peers), "token": .bytes(Data(body.prefix(8))),
        ]
        return Bencode.encode(["t": .bytes(transaction), "y": "r", "r": reply])
      }
      guard let (mode, body) = replies.next() else {
        socket.send(proper(Data()), to: from)
        return
      }
      switch mode % 4 {
      case 0: socket.send(proper(body), to: from)
      case 1: socket.send(Bencode.encode(["t": .bytes(transaction), "y": "e", "e": [.int(Int(body.first ?? 201)), .bytes(body)]]), to: from)
      case 2:
        socket.send(body, to: from)
        socket.send(proper(Data()), to: from)
      default:
        socket.send(Bencode.encode(["t": .bytes(body.prefix(4)), "y": "r", "r": ["id": .bytes(body)]]), to: from)
        socket.send(proper(Data(body.reversed())), to: from)
      }
    }
    guard let fake = made else { return }
    box.socket.withLock { $0 = fake }
    defer { fake.close() }

    let node = DHTNode(nodeID: bytes.bool() ? Data(ownID.reversed().prefix(20)) : nil, routers: [])
    let fakeAddress = PeerAddress(host: "127.0.0.1", port: fake.localPort), nodeAddress = PeerAddress(host: "127.0.0.1", port: link.port)
    await node.start(on: link, knownNodes: [fakeAddress])
    // Questions of the fake node's own: well formed or not, and an announcement with a token it was given, if any.
    let target = bytes.bytes(20)
    for _ in 0..<Int(bytes.byte() % 6) {
      let method = ["ping", "find_node", "get_peers", "announce_peer", "vote", "sample_infohashes"][Int(bytes.byte()) % 6]
      var arguments: [Data: BencodeValue] = [Data("id".utf8): .bytes(bytes.bool() ? Data(ownID.prefix(20)) : bytes.chunk())]
      arguments[Data("target".utf8)] = .bytes(target)
      arguments[Data("info_hash".utf8)] = .bytes(bytes.bool() ? target : bytes.chunk())
      arguments[Data("token".utf8)] = .bytes(found.lastToken ?? bytes.chunk())
      arguments[Data("port".utf8)] = .int(Int(bytes.word()))
      arguments[Data("implied_port".utf8)] = .int(Int(bytes.byte() % 2))
      let question: BencodeValue = ["t": .bytes(bytes.bytes(2)), "y": "q", "q": .string(method), "a": .dictionary(arguments)]
      fake.send(bytes.byte() % 8 == 0 ? bytes.chunk() : Bencode.encode(question), to: nodeAddress)
      try? await Task.sleep(for: .milliseconds(20))
    }
    let wanted = target.count == 20 ? target : Data(repeating: 0x42, count: 20), announced: UInt16? = bytes.bool() ? 6881 : nil
    let search = Task { await node.getPeers(infoHash: wanted, announcePort: announced) { found.add($0) } }
    for _ in 0..<150 where !search.isCancelled {
      try? await Task.sleep(for: .milliseconds(10))
      if await node.nodeCount > 0, found.all.count > 0 { break }
    }
    try? await Task.sleep(for: .milliseconds(200))
    await node.stop()
    await search.value
    guard found.all.allSatisfy(\.isValidPeer) else { throw Violation("the DHT handed out an address that isn't a peer's") }
    let known = await node.exportNodes()
    guard known.count <= 160 * 8, known.allSatisfy({ $0.isValidPeer && !$0.isIPv6 }) else { throw Violation("the DHT's table holds what it may not") }
  }

  static var dhtSeeds: [Data] {
    // Each seed is a list of parts of stated type: added up in one expression, they're too much for the compiler.
    let first: [Data] = [
      Data([3, 0]), Bytes.chunk(Data(repeating: 0x31, count: 46)), Data([0]), Bytes.chunk(Data(repeating: 0x32, count: 26)),
      Data([1]), Bytes.chunk(Data([203])), Data(repeating: 0x55, count: 20), Data(repeating: 0x42, count: 20),
      Data([4, 2, 1, 1, 0, 0x1A, 0xE1, 1, 3, 1, 1, 0, 0x1A, 0xE1, 0, 0, 1, 1, 0, 0, 0, 0, 1]),
    ]
    let second: [Data] = [
      Data([2, 2]), Bytes.chunk(Data("d1:t2:xx1:y1:re".utf8)), Data([3]), Bytes.chunk(Data(repeating: 9, count: 40)), Data(repeating: 1, count: 40),
    ]
    let third: [Data] = [Data([0]), Data(repeating: 0x10, count: 20), Data(repeating: 0x20, count: 20), Data([0])]
    return [first, second, third].map { Data($0.joined()) }
  }

  // MARK: Local Peer Discovery

  final class Announcements: Sendable {
    private let seen = Mutex<[(hash: Data, peer: PeerAddress)]>([])
    func add(_ hash: Data, _ peer: PeerAddress) { seen.withLock { if $0.count < 10_000 { $0.append((hash, peer)) } } }
    func take() -> [(hash: Data, peer: PeerAddress)] { seen.withLock { defer { $0 = [] }; return $0 } }
  }

  /// Local Peer Discovery (BEP 14): an announcement as it arrives on its port, followed by one that marks the end. Its socket
  /// joins the multicast group, which the routers of the network hear about, so it only runs with SWIRL_FUZZ_MULTICAST, as
  /// run.sh sets it, and not in every test run.
  static func localDiscovery(_ input: Data) async throws {
    guard ProcessInfo.processInfo.environment["SWIRL_FUZZ_MULTICAST"] != nil, let announcements = discovery?.announcements, let sender = try? UDPSocket(port: 0, queue: DispatchQueue(label: "Swirl.fuzz.lpd"), handler: { _, _ in })
    else { return }
    defer { sender.close() }
    _ = announcements.take()
    let address = PeerAddress(host: "127.0.0.1", port: LocalPeerDiscovery.port)
    sender.send(input, to: address)
    let marker = Data(repeating: 0xFE, count: 20)
    sender.send(Data("BT-SEARCH * HTTP/1.1\r\nHost: 239.192.152.143:6771\r\nPort: 1\r\nInfohash: \(marker.hexString)\r\ncookie: fuzz-end\r\n\r\n\r\n".utf8), to: address)
    var seen: [(hash: Data, peer: PeerAddress)] = []
    for _ in 0..<200 {
      seen += announcements.take()
      if seen.contains(where: { $0.hash == marker }) { break }
      try? await Task.sleep(for: .milliseconds(5))
    }
    // Others on the network may announce meanwhile, from their own addresses; what the input names came from this Mac.
    let named = String(decoding: input, as: UTF8.self).lowercased()
    for (hash, peer) in seen {
      guard hash.count == 20, peer.isValidPeer, peer.host == "127.0.0.1" || (hash != marker && !named.contains(hash.hexString)) else {
        throw Violation("an announcement was taken for \(peer) and \(hash.hexString)")
      }
    }
  }

  /// Local Peer Discovery on its own port, for all inputs: a port can only be shared so far. Nil where multicast isn't there.
  private static let discovery: (finder: LocalPeerDiscovery, announcements: Announcements)? = {
    let announcements = Announcements()
    let finder = try? LocalPeerDiscovery(factory: NetworkFactory(policy: OnlyThisMac())) { hash, peer in announcements.add(hash, peer) }
    return finder.map { ($0, announcements) }
  }()

  static var discoverySeeds: [Data] {
    [
      "BT-SEARCH * HTTP/1.1\r\nHost: 239.192.152.143:6771\r\nPort: 6881\r\nInfohash: c12fe1c06bba254a9dc9f519b335aa7c1367a88a\r\nInfohash: 0123456789abcdef0123456789abcdef01234567\r\ncookie: abc\r\n\r\n\r\n",
      "BT-SEARCH * HTTP/1.1\r\nPort: 0\r\nInfohash: zz\r\n\r\n", "BT-SEARCH\r\nport:65536\r\ninfohash:c12fe1c06bba254a9dc9f519b335aa7c1367a88a\r\n\r\n",
      "NOTIFY * HTTP/1.1\r\n\r\n",
    ].map { Data($0.utf8) }
  }

  // MARK: The library

  /// What the library keeps for a transfer, as it's read when the app opens: a record of the database with its resume
  /// state, which may be damaged, and the settings that sit beside it. Every record becomes a transfer the way it does at
  /// launch, and its files must stay inside its folder whatever the record says.
  static func library(_ input: Data) async throws {
    var bytes = Bytes(input)
    let lab = FuzzLab.shared
    let torrents = await lab.torrents()
    guard torrents.count >= 3 else { return }
    let folder = await lab.scratch()
    defer { try? FileManager.default.removeItem(at: folder) }
    let choice = Int(bytes.byte())
    let resumeData = bytes.chunk(), extra = bytes.chunk(), values = (0..<3).map { _ in bytes.chunk() }
    var metainfo: Data?, rawInfo: Data?, magnet: String?
    switch choice % 6 {
    case 0, 1, 2: metainfo = torrents[choice % 3].data
    case 3: rawInfo = torrents[choice / 6 % 3].metainfo.info.rawInfo
    case 4: magnet = String(decoding: extra, as: UTF8.self)
    default: metainfo = extra
    }
    // A record as Swirl writes it, from the input's values, or the input's own bytes where those don't read.
    let decoder = JSONDecoder()
    var resume = (try? decoder.decode(ResumeState.self, from: resumeData)) ?? Self.resume(&bytes)
    let isReadable = (try? decoder.decode(ResumeState.self, from: resumeData)) != nil || resumeData.isEmpty
    resume.savePath = folder.path
    resume.magnetURI = magnet ?? resume.magnetURI
    // Nothing may start: a transfer that starts would go out to the addresses the record names.
    resume.forceStart = false
    let blob = isReadable ? ((try? JSONEncoder().encode(resume)) ?? Data()) : resumeData
    let id = TorrentID(rawValue: bytes.bool() ? String(repeating: "ab", count: 20) : String(decoding: bytes.chunk(), as: UTF8.self))
    let database = ResumeDatabase(url: folder.appending(path: "Library.sqlite"))
    let isAdded = (try? await database.add(id: id, metainfo: metainfo, rawInfo: rawInfo, resume: resume)) != nil
    await database.close()
    guard isAdded, Self.overwrite(folder.appending(path: "Library.sqlite"), id: id, resume: blob) else { return }

    let reopened = ResumeDatabase(url: folder.appending(path: "Library.sqlite"))
    defer { Task { await reopened.close() } }
    for (key, value) in zip(["stats", "dht.nodes", "unreadable"], values) { try? await reopened.setValue(value, for: key) }
    let stored = (try? await reopened.loadAll()) ?? []
    let unreadable = await reopened.unreadable
    if isReadable, stored.isEmpty, !unreadable.isEmpty { throw Violation("a record that reads was called unreadable") }
    if !isReadable, !stored.isEmpty { throw Violation("a damaged record was read as a transfer") }
    // As TorrentSession.start reads them.
    if let data = try? await reopened.value(for: "stats") { _ = try? JSONDecoder().decode([Int64].self, from: data) }
    if let data = try? await reopened.value(for: "dht.nodes") { _ = try? JSONDecoder().decode([PeerAddress].self, from: data) }
    if let data = try? await reopened.value(for: "unreadable") { _ = try? JSONDecoder().decode(Set<String>.self, from: data) }
    await reopened.close()

    let session = await lab.librarySession()
    for record in stored {
      guard (try? await session.restore(record)) != nil, let controller = await session.controllers[record.id] else { continue }
      await controller.keepPlace()
      _ = await controller.snapshot()
      let details = await controller.details()
      for file in details.files {
        guard let url = await controller.fileURL(file.index) else { continue }
        let inside = url.standardizedFileURL.path, root = folder.standardizedFileURL.path
        guard inside.hasPrefix(root + "/") else { throw Violation("a saved transfer's file is outside its folder: \(inside)") }
      }
      await session.unregister(record.id)
      await session.places.release(record.id)
    }
  }

  /// A resume state from the input's values, for records whose own bytes don't read.
  private static func resume(_ bytes: inout Bytes) -> ResumeState {
    var resume = ResumeState(name: String(decoding: bytes.chunk(), as: UTF8.self), savePath: "")
    if bytes.bool() { resume.have = bytes.chunk() }
    if bytes.bool() { resume.pieceCount = Int(bytes.word()) - 1 }
    if bytes.bool() { resume.filePriorities = (0..<Int(bytes.byte() % 8)).map { _ in Int(bytes.byte()) - 2 } }
    for _ in 0..<Int(bytes.byte() % 4) {
      resume.renames[Int(bytes.byte()) - 1] = String(decoding: bytes.chunk(), as: UTF8.self).split(separator: "/", omittingEmptySubsequences: false).map(String.init)
    }
    if bytes.bool() { resume.folder = String(decoding: bytes.chunk(), as: UTF8.self) }
    resume.needsPlace = bytes.bool() ? bytes.bool() : nil
    let states: [ResumeState.UserState] = [.active, .paused, .stopped]
    resume.userState = states[Int(bytes.byte()) % 3]
    resume.sequential = bytes.bool()
    resume.labels = (0..<Int(bytes.byte() % 3)).map { _ in String(decoding: bytes.chunk(), as: UTF8.self) }
    resume.trackers = [[String(decoding: bytes.chunk(), as: UTF8.self)]]
    resume.peers = (0..<Int(bytes.byte() % 3)).map { _ in PeerAddress(host: "203.0.113.\(bytes.byte())", port: bytes.word()) }
    resume.queuePosition = Int(bytes.word()) - 100
    resume.ratioLimit = bytes.bool() ? Double(bytes.byte()) / 10 : nil
    resume.seedTimeLimitMinutes = bytes.bool() ? Int(bytes.word()) - 10 : nil
    resume.priority = bytes.bool() ? Int(bytes.byte()) : nil
    resume.cleanlyStopped = bytes.bool() ? bytes.bool() : nil
    resume.uploadedTotal = Int64(bytes.uint32())
    resume.downloadedTotal = -Int64(bytes.word())
    return resume
  }

  /// Puts bytes into a record's resume column, the way a damaged or old file would have them.
  private static func overwrite(_ file: URL, id: TorrentID, resume: Data) -> Bool {
    var handle: OpaquePointer?
    defer { sqlite3_close(handle) }
    guard sqlite3_open_v2(file.path, &handle, SQLITE_OPEN_READWRITE, nil) == SQLITE_OK else { return false }
    var statement: OpaquePointer?
    guard sqlite3_prepare_v2(handle, "UPDATE torrents SET resume = ?1 WHERE id = ?2", -1, &statement, nil) == SQLITE_OK else { return false }
    defer { sqlite3_finalize(statement) }
    let transient = unsafeBitCast(-1, to: sqlite3_destructor_type.self)
    _ = resume.withUnsafeBytes { sqlite3_bind_blob(statement, 1, $0.baseAddress, Int32($0.count), transient) }
    _ = sqlite3_bind_text(statement, 2, id.rawValue, -1, transient)
    return sqlite3_step(statement) == SQLITE_DONE && sqlite3_changes(handle) == 1
  }

  static var librarySeeds: [Data] {
    var seeds: [Data] = []
    var state = ResumeState(name: "Album", savePath: "/")
    state.have = Data([0xFF, 0x80])
    state.pieceCount = 9
    state.filePriorities = [4, 0, 2, 1]
    state.renames = [1: ["photos", "..", "x.raw"], 9: ["nowhere"]]
    state.folder = "../outside"
    state.labels = ["Photos"]
    let json = (try? JSONEncoder().encode(state)) ?? Data()
    for choice: UInt8 in [0, 1, 2, 3, 4, 5] {
      seeds.append(Data([choice]) + Bytes.chunk(json) + Bytes.chunk(Data("magnet:?xt=urn:btih:c12fe1c06bba254a9dc9f519b335aa7c1367a88a".utf8))
        + Bytes.chunk(Data("[1,2]".utf8)) + Bytes.chunk(Data("[{\"host\":\"203.0.113.1\",\"port\":6881}]".utf8)) + Bytes.chunk(Data("[\"a\"]".utf8)) + Data([1]))
    }
    seeds.append(Data([1]) + Bytes.chunk(Data("{\"name\":\"only a name\"}".utf8)) + Data(repeating: 0, count: 12))
    seeds.append(Data([2]) + Bytes.chunk(Data("{\"name\":".utf8)) + Data(repeating: 1, count: 30))
    return seeds
  }
}
