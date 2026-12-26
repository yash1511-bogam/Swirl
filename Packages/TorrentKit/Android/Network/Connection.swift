import Android
import Dispatch
import Foundation
import Synchronization

/// A TCP connection or connected UDP socket. Everything happens on its own queue.
public final class NWConnection: @unchecked Sendable {
  public enum State: Sendable {
    case setup, preparing, ready, cancelled
    case waiting(NWError)
    case failed(NWError)
  }
  public final class ContentContext: Sendable {}
  public enum SendCompletion: Sendable {
    case contentProcessed(@Sendable (NWError?) -> Void)
    case idempotent
  }
  public struct Path: Sendable { public let remoteEndpoint: NWEndpoint? }
  public typealias Received = @Sendable (Data?, ContentContext?, Bool, NWError?) -> Void

  private struct Reading {
    var minimum: Int, maximum: Int
    var completion: Received
  }
  private struct Writing {
    var data: Data
    var done = 0
    var completion: SendCompletion
  }

  public let endpoint: NWEndpoint
  private let queue = DispatchQueue(label: "Swirl.connection", qos: .utility)
  private let handler = Mutex<(@Sendable (State) -> Void)?>(nil)
  private let remote = Mutex<NWEndpoint?>(nil)
  private let isDatagram: Bool, noDelay: Bool, keepalive: Int32, timeout: Int

  private var fd: Int32 = -1
  private var isReady = false, isOver = false, isAtEnd = false
  private var readSource: DispatchSourceRead?, writeSource: DispatchSourceWrite?
  private var isReadArmed = false, isWriteArmed = false
  private var received = Data()
  private var reads: [Reading] = [], writes: [Writing] = []
  /// Someone waiting for an answer holds on to the connection, even if nobody else does.
  private var waiting: NWConnection?

  public var stateUpdateHandler: (@Sendable (State) -> Void)? {
    get { handler.withLock { $0 } }
    set { handler.withLock { $0 = newValue } }
  }
  public var currentPath: Path? { remote.withLock { Path(remoteEndpoint: $0) } }

  public init(to endpoint: NWEndpoint, using parameters: NWParameters) {
    self.endpoint = endpoint
    isDatagram = parameters.isDatagram
    noDelay = parameters.options.noDelay
    keepalive = parameters.options.enableKeepalive ? Int32(parameters.options.keepaliveIdle) : 0
    timeout = parameters.options.connectionTimeout
  }

  public convenience init(host: NWEndpoint.Host, port: NWEndpoint.Port, using parameters: NWParameters) {
    self.init(to: .hostPort(host: host, port: port), using: parameters)
  }

  /// A connection that a listener accepted.
  init(accepted fd: Int32, from endpoint: NWEndpoint, using parameters: NWParameters) {
    self.endpoint = endpoint
    self.fd = fd
    isDatagram = false
    noDelay = parameters.options.noDelay
    keepalive = parameters.options.enableKeepalive ? Int32(parameters.options.keepaliveIdle) : 0
    timeout = 0
    remote.withLock { $0 = endpoint }
  }

  deinit { shut() }

  // MARK: Opening

  public func start(queue _: DispatchQueue) {
    queue.async { [self] in
      guard !isOver, !isReady else { return }
      waiting = self
      if fd >= 0 {
        configure()
        return ready()
      }
      report(.preparing)
      if timeout > 0 {
        queue.asyncAfter(deadline: .now() + .seconds(timeout)) { [weak self] in
          guard let self, !self.isReady else { return }
          self.fail(.posix(ETIMEDOUT))
        }
      }
      if case .hostPort(.name, _) = endpoint {
        DispatchQueue.global(qos: .utility).async { [self] in
          let result = SocketAddress.resolve(endpoint)
          queue.async { [self] in resolved(result) }
        }
      } else {
        resolved(SocketAddress.resolve(endpoint))
      }
    }
  }

  private func resolved(_ result: Result<[SocketAddress], NWError>) {
    guard !isOver else { return }
    switch result {
    case .failure(let error): fail(error)
    case .success(let addresses): connect(addresses[...], .posix(EHOSTUNREACH))
    }
  }

  /// Tries one address after another.
  private func connect(_ addresses: ArraySlice<SocketAddress>, _ last: NWError) {
    guard let address = addresses.first else { return fail(last) }
    let rest = addresses.dropFirst()
    let fd = socket(address.family, Int32(isDatagram ? SOCK_DGRAM : SOCK_STREAM) | Int32(SOCK_CLOEXEC) | Int32(SOCK_NONBLOCK), 0)
    guard fd >= 0 else { return connect(rest, .posix(errno)) }
    self.fd = fd
    configure()
    remote.withLock { $0 = address.endpoint }
    if address.use({ Android.connect(fd, $0, $1) }) == 0 { return ready() }
    guard errno == EINPROGRESS else {
      let code = errno
      closeSocket()
      return connect(rest, .posix(code))
    }
    let source = DispatchSource.makeWriteSource(fileDescriptor: fd, queue: queue)
    source.setEventHandler { [weak self] in
      guard let self, !self.isOver, !self.isReady else { return }
      var code: Int32 = 0, size = socklen_t(MemoryLayout<Int32>.size)
      getsockopt(fd, SOL_SOCKET, SO_ERROR, &code, &size)
      if code == 0 {
        source.suspend()
        self.isWriteArmed = false
        self.writeSource = source
        self.ready()
      } else {
        self.writeSource = source
        self.isWriteArmed = true
        self.closeSocket()
        self.connect(rest, .posix(code))
      }
    }
    writeSource = source
    isWriteArmed = true
    source.resume()
  }

  private func configure() {
    func set(_ level: Int32, _ option: Int32, _ value: Int32) {
      var value = value
      setsockopt(fd, level, option, &value, socklen_t(MemoryLayout<Int32>.size))
    }
    guard !isDatagram else { return }
    if noDelay { set(Int32(IPPROTO_TCP), TCP_NODELAY, 1) }
    if keepalive > 0 {
      set(SOL_SOCKET, SO_KEEPALIVE, 1)
      set(Int32(IPPROTO_TCP), TCP_KEEPIDLE, keepalive)
    }
  }

  private func ready() {
    isReady = true
    report(.ready)
    write()
    read()
    settle()
  }

  // MARK: Receiving

  public func receive(minimumIncompleteLength minimum: Int, maximumLength maximum: Int, completion: @escaping Received) {
    queue.async { [self] in
      guard !isOver else { return completion(nil, nil, true, .posix(ECANCELED)) }
      reads.append(Reading(minimum: max(minimum, 1), maximum: maximum, completion: completion))
      waiting = self
      read()
      settle()
    }
  }

  public func receiveMessage(completion: @escaping Received) {
    receive(minimumIncompleteLength: 1, maximumLength: 65_536, completion: completion)
  }

  private func read() {
    guard isReady, !isOver else { return }
    while let next = reads.first {
      if received.count >= next.minimum || (isAtEnd && !received.isEmpty) {
        reads.removeFirst()
        let data = Data(received.prefix(next.maximum))
        received = received.count == data.count ? Data() : Data(received.dropFirst(data.count))
        next.completion(data, nil, isDatagram || (isAtEnd && received.isEmpty), nil)
        continue
      }
      if isAtEnd {
        reads.removeFirst()
        next.completion(nil, nil, true, nil)
        continue
      }
      // Little is read in advance, so the sender slows down when nobody takes the data.
      let wanted = isDatagram ? 65_536 : max(next.minimum - received.count, 65_536)
      var code: Int32 = 0
      let count = withUnsafeTemporaryAllocation(byteCount: wanted, alignment: 16) { buffer in
        let count = recv(fd, buffer.baseAddress, wanted, 0)
        if count > 0 { received.append(contentsOf: UnsafeRawBufferPointer(rebasing: buffer[..<count])) } else { code = errno }
        return count
      }
      if count > 0 { continue }
      if count == 0 {
        if !isDatagram { isAtEnd = true }
        continue
      }
      if code == EINTR { continue }
      if code == EAGAIN { return armRead(true) }
      return fail(.posix(code))
    }
    armRead(false)
  }

  private func armRead(_ isOn: Bool) {
    guard isOn != isReadArmed else { return }
    if readSource == nil {
      let source = DispatchSource.makeReadSource(fileDescriptor: fd, queue: queue)
      source.setEventHandler { [weak self] in
        self?.read()
        self?.settle()
      }
      readSource = source
    }
    isReadArmed = isOn
    if isOn { readSource?.resume() } else { readSource?.suspend() }
  }

  // MARK: Sending

  public func send(content: Data?, completion: SendCompletion) {
    queue.async { [self] in
      guard !isOver else {
        if case .contentProcessed(let done) = completion { done(.posix(ECANCELED)) }
        return
      }
      writes.append(Writing(data: content ?? Data(), completion: completion))
      waiting = self
      write()
      settle()
    }
  }

  private func write() {
    guard isReady, !isOver else { return }
    while let next = writes.first {
      let count = next.data.withUnsafeBytes { bytes in
        next.done == bytes.count ? 0 : Android.send(fd, bytes.baseAddress! + next.done, bytes.count - next.done, Int32(MSG_NOSIGNAL))
      }
      if count < 0 {
        if errno == EINTR { continue }
        if errno == EAGAIN { return armWrite(true) }
        // A datagram that nobody took says nothing about the next one.
        if !isDatagram { return fail(.posix(errno)) }
      }
      if !isDatagram, next.done + count < next.data.count {
        writes[0].done += count
        continue
      }
      writes.removeFirst()
      if case .contentProcessed(let done) = next.completion { done(nil) }
    }
    armWrite(false)
  }

  private func armWrite(_ isOn: Bool) {
    guard isOn != isWriteArmed else { return }
    if writeSource == nil { writeSource = DispatchSource.makeWriteSource(fileDescriptor: fd, queue: queue) }
    isWriteArmed = isOn
    if isOn {
      writeSource?.setEventHandler { [weak self] in
        self?.write()
        self?.settle()
      }
      writeSource?.resume()
    } else {
      writeSource?.suspend()
    }
  }

  // MARK: Closing

  public func cancel() {
    queue.async { [self] in
      guard !isOver else { return }
      end(.posix(ECANCELED))
      report(.cancelled)
    }
  }

  private func fail(_ error: NWError) {
    guard !isOver else { return }
    end(error)
    report(.failed(error))
  }

  private func end(_ error: NWError) {
    isOver = true
    let reads = reads, writes = writes
    self.reads = []
    self.writes = []
    for read in reads { read.completion(nil, nil, true, error) }
    for write in writes { if case .contentProcessed(let done) = write.completion { done(error) } }
    closeSocket()
    waiting = nil
  }

  private func closeSocket() {
    shut()
    readSource = nil
    writeSource = nil
    isReadArmed = false
    isWriteArmed = false
    fd = -1
  }

  /// The socket may only close once Dispatch no longer watches it.
  private func shut() {
    guard fd >= 0 else { return }
    let fd = fd, sources = [readSource as (any DispatchSourceProtocol)?, writeSource].compactMap(\.self)
    guard !sources.isEmpty else {
      close(fd)
      return
    }
    let group = DispatchGroup()
    for source in sources {
      group.enter()
      source.setCancelHandler { group.leave() }
      source.cancel()
    }
    // One that's suspended never finds out that it was cancelled.
    if !isReadArmed { readSource?.resume() }
    if !isWriteArmed { writeSource?.resume() }
    group.notify(queue: .global(qos: .utility)) { close(fd) }
  }

  private func settle() {
    if isReady, reads.isEmpty, writes.isEmpty { waiting = nil }
  }

  private func report(_ state: State) { handler.withLock { $0 }?(state) }
}
