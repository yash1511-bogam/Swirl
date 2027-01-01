import Foundation
import Synchronization

#if canImport(FoundationNetworking)
import FoundationNetworking
#endif

// What DownloadKit gets from the app around it. It knows neither the torrent engine nor CloudStorage nor the network
// route, so each of those is handed over as one of these. Everything has a plain version of its own for when there's none.

// MARK: The network

/// How DownloadKit reaches servers. The app's follows its network route (direct, through a proxy, or through one interface),
/// so that downloads take the same way as everything else: `RoutedDownloadNetwork`, which is also what's used when the app
/// hands over none. Tests hand over one that reaches their own server.
public protocol DownloadNetwork: Sendable {
  /// The session of one connection, for `configuration`, with the route's own settings added. Each connection of a download
  /// gets one of its own, so that it has its own TCP or QUIC connection.
  func makeSession(configuration: @escaping @Sendable () -> URLSessionConfiguration, delegate: any URLSessionDelegate & Sendable) -> any DownloadSession
  /// The addresses `host` leads to, looked up the way connections will go, as numbers ("192.0.2.1", "2001:db8::1"). Nil where
  /// something else looks names up, such as a proxy: then only addresses that are written as numbers are checked beforehand.
  func addresses(of host: String) async throws -> [String]?
  /// Whether the address a connection ends up with is the server's own, so that it can be checked once more afterwards.
  /// False through a proxy, whose own address is what the system reports.
  var connectsDirectly: Bool { get }
  /// This device's own addresses, which no link from elsewhere may lead to.
  func deviceAddresses() -> [String]
  /// Why an address may not be visited although it's public, such as one that a blocklist names, in words people see; nil
  /// if it may. It's asked about every address that's written in numbers or that a name leads to, before every request
  /// and after every redirect, and about the one a connection went to.
  func refusal(of address: String) -> String?
  /// Hears what the check found right before a request goes to `host`: whether it's on this device or in the same network,
  /// which only an address the person typed may be. A way that looks the name up again, such as Swirl's relay, keeps to it.
  func willConnect(to host: String, port: Int, isLocal: Bool)
  /// Whether a request to `host` may ask for HTTP/3, which goes over QUIC and so over UDP: only where the system has it,
  /// and where connections go straight to the server for UDP as well as TCP. Never through a proxy or Swirl's relay.
  func allowsHTTP3(to host: String) -> Bool
}

extension DownloadNetwork {
  public func deviceAddresses() -> [String] { DeviceAddresses.current() }
  public func refusal(of address: String) -> String? { nil }
  public func willConnect(to host: String, port: Int, isLocal: Bool) {}
  public func allowsHTTP3(to host: String) -> Bool { false }
}

/// Where one connection's requests go: the session for the way they go now.
public protocol DownloadSession: Sendable {
  /// A task for `request`, not started yet. It waits while the way isn't ready, and throws while it may not go at all.
  func task(for request: URLRequest) async throws -> URLSessionDataTask
  /// Ends everything it loads.
  func close()
}

/// A session that goes wherever its own configuration says, for networks that decide the way themselves, such as tests'
/// that reach their own server.
public final class FixedDownloadSession: DownloadSession {
  private let session: URLSession

  public init(_ session: URLSession) { self.session = session }

  public func task(for request: URLRequest) async throws -> URLSessionDataTask { session.dataTask(with: request) }

  public func close() { session.invalidateAndCancel() }
}

// MARK: Memory

/// Memory that's counted for some bytes. It goes back with `release`, or when nobody keeps the hold anymore.
public protocol DownloadMemoryHold: Sendable {
  /// Gives back this many of its bytes.
  func release(_ bytes: Int)
}

/// What one download may keep in memory.
public protocol DownloadMemoryAccount: Sendable {
  /// Counts `bytes`, waiting until there's room for them. Nil if there never will be for so much at once, or if the task
  /// was cancelled.
  func hold(_ bytes: Int) async -> (any DownloadMemoryHold)?
  /// Counts `bytes` if there's room right now.
  func holdNow(_ bytes: Int) -> (any DownloadMemoryHold)?
  /// The download is done with it. Everything it still had counted goes back.
  func close()
}

/// The app's memory for data on its way. DownloadKit doesn't know the torrent engine, whose budget it is, so the app hands
/// it over as this, the way CloudStorage gets it as `CloudMemory`.
public protocol DownloadMemory: Sendable {
  /// Opens an account for one download, promised `need` bytes, waiting while there's no room for that.
  func open(_ owner: String, need: Int) async -> any DownloadMemoryAccount
}

/// A memory limit of its own, for when the app has no budget to hand over. Tests read the most it ever counted at once.
public final class DownloadMemoryLimit: DownloadMemory {
  private struct Waiter {
    var id: Int
    var bytes: Int
    var continuation: CheckedContinuation<Bool, Never>
  }
  private struct State {
    var used = 0
    var most = 0
    var waiting: [Waiter] = []
    var next = 0
  }
  public let limit: Int
  private let state = Mutex(State())

  public init(limit: Int = 64 << 20) { self.limit = max(limit, 1 << 20) }

  /// What's counted right now, and the most that ever was.
  public var used: Int { state.withLock { $0.used } }
  public var mostUsed: Int { state.withLock { $0.most } }

  public func open(_ owner: String, need: Int) async -> any DownloadMemoryAccount { Account(self) }

  fileprivate func takeNow(_ bytes: Int) -> Bool {
    let limit = limit
    return state.withLock { state in
      // Whoever waits already goes first.
      guard state.waiting.isEmpty, state.used + bytes <= limit else { return false }
      state.used += bytes
      state.most = max(state.most, state.used)
      return true
    }
  }

  fileprivate func take(_ bytes: Int) async -> Bool {
    guard bytes <= limit else { return false }
    if takeNow(bytes) { return true }
    let limit = limit
    let id = state.withLock { state -> Int in
      state.next += 1
      return state.next
    }
    return await withTaskCancellationHandler {
      await withCheckedContinuation { (continuation: CheckedContinuation<Bool, Never>) in
        let granted = state.withLock { state -> Bool? in
          if state.waiting.isEmpty, state.used + bytes <= limit {
            state.used += bytes
            state.most = max(state.most, state.used)
            return true
          }
          // Checked under the lock that the cancellation takes too, so that one cancelled just now isn't left waiting.
          if Task.isCancelled { return false }
          state.waiting.append(Waiter(id: id, bytes: bytes, continuation: continuation))
          return nil
        }
        if let granted { continuation.resume(returning: granted) }
      }
    } onCancel: {
      let (waiter, ready) = state.withLock { state -> (CheckedContinuation<Bool, Never>?, [CheckedContinuation<Bool, Never>]) in
        guard let index = state.waiting.firstIndex(where: { $0.id == id }) else { return (nil, []) }
        let waiter = state.waiting.remove(at: index).continuation
        // Those behind it may fit now.
        return (waiter, Self.admit(&state, limit: limit))
      }
      waiter?.resume(returning: false)
      for continuation in ready { continuation.resume(returning: true) }
    }
  }

  fileprivate func give(_ bytes: Int) {
    guard bytes > 0 else { return }
    let limit = limit
    let ready = state.withLock { state -> [CheckedContinuation<Bool, Never>] in
      state.used = max(0, state.used - bytes)
      return Self.admit(&state, limit: limit)
    }
    for continuation in ready { continuation.resume(returning: true) }
  }

  /// Counts the bytes of those who wait, in turn, as long as they fit.
  private static func admit(_ state: inout State, limit: Int) -> [CheckedContinuation<Bool, Never>] {
    var ready: [CheckedContinuation<Bool, Never>] = []
    while let first = state.waiting.first, state.used + first.bytes <= limit {
      state.waiting.removeFirst()
      state.used += first.bytes
      state.most = max(state.most, state.used)
      ready.append(first.continuation)
    }
    return ready
  }

  private final class Account: DownloadMemoryAccount {
    let limit: DownloadMemoryLimit
    /// What this account still has counted, so that closing it gives everything back.
    let held = Mutex(0)

    init(_ limit: DownloadMemoryLimit) { self.limit = limit }

    func hold(_ bytes: Int) async -> (any DownloadMemoryHold)? {
      guard bytes > 0 else { return Hold(self, 0) }
      guard await limit.take(bytes) else { return nil }
      held.withLock { $0 += bytes }
      return Hold(self, bytes)
    }

    func holdNow(_ bytes: Int) -> (any DownloadMemoryHold)? {
      guard bytes > 0 else { return Hold(self, 0) }
      guard limit.takeNow(bytes) else { return nil }
      held.withLock { $0 += bytes }
      return Hold(self, bytes)
    }

    func close() {
      let all = held.withLock { held -> Int in
        defer { held = 0 }
        return held
      }
      limit.give(all)
    }

    func give(_ bytes: Int) {
      let given = held.withLock { held -> Int in
        let given = min(held, bytes)
        held -= given
        return given
      }
      limit.give(given)
    }
  }

  private final class Hold: DownloadMemoryHold {
    let account: Account
    let left: Mutex<Int>

    init(_ account: Account, _ bytes: Int) {
      self.account = account
      left = Mutex(bytes)
    }

    func release(_ bytes: Int) {
      let given = left.withLock { left -> Int in
        let given = min(max(bytes, 0), left)
        left -= given
        return given
      }
      if given > 0 { account.give(given) }
    }

    deinit { release(.max) }
  }
}

// MARK: Speed

/// What may be received per second. The app hands over the engine's limits for everything, so that web downloads share
/// them with torrents.
public protocol DownloadBandwidth: Sendable {
  /// Waits until `bytes` more may be received, and counts them. Returns at once when there's no limit.
  func take(_ bytes: Int) async
}

/// A limit of its own: for one download, or for everything when the app has none to hand over.
public final class DownloadSpeedLimit: DownloadBandwidth {
  private struct State {
    var rate: Int?
    var tokens: Double = 0
    var last = ContinuousClock.now
  }
  private let state: Mutex<State>

  public init(bytesPerSecond: Int? = nil) {
    let rate = bytesPerSecond.flatMap { $0 > 0 ? $0 : nil }
    state = Mutex(State(rate: rate, tokens: Double(rate ?? 0)))
  }

  public var bytesPerSecond: Int? { state.withLock { $0.rate } }

  public func set(_ bytesPerSecond: Int?) {
    state.withLock { state in
      Self.refill(&state)
      state.rate = bytesPerSecond.flatMap { $0 > 0 ? $0 : nil }
      if let rate = state.rate { state.tokens = min(state.tokens, Double(rate)) }
    }
  }

  public func take(_ bytes: Int) async {
    while !Task.isCancelled {
      let wait = state.withLock { state -> Double in
        Self.refill(&state)
        guard let rate = state.rate else { return 0 }
        // A chunk larger than a second's worth goes when the bucket is full, and the next ones wait for what it took.
        if state.tokens >= Double(bytes) || state.tokens >= Double(rate) {
          state.tokens -= Double(bytes)
          return 0
        }
        return (min(Double(bytes), Double(rate)) - state.tokens) / Double(rate)
      }
      if wait <= 0 { return }
      try? await Task.sleep(for: .milliseconds(Int(min(wait, 1) * 1000) + 1))
    }
  }

  private static func refill(_ state: inout State) {
    let now = ContinuousClock.now
    let elapsed = (now - state.last).inSeconds
    state.last = now
    guard let rate = state.rate else { return }
    state.tokens = min(Double(rate), state.tokens + elapsed * Double(rate))
  }
}

/// Several limits at once: the download's own and the one for everything.
struct BandwidthChain: DownloadBandwidth {
  var limits: [any DownloadBandwidth]

  func take(_ bytes: Int) async {
    for limit in limits { await limit.take(bytes) }
  }
}

// MARK: Signing in

/// Where the person's names, passwords, cookies and headers are kept: the app's encrypted store. DownloadKit only reads them
/// while it needs them, and never writes them anywhere.
public protocol DownloadSignIns: Sendable {
  /// What the person gave for this download. It only ever goes to the server of the download's own address, never to one
  /// that a redirect or a mirror leads to.
  func signIn(for download: DownloadID) async -> DownloadSignIn?
}

// MARK: Destinations that aren't this device

/// A file on its way somewhere else, such as cloud storage, from its first byte to its last.
public protocol DownloadStream: Sendable {
  /// Where the next bytes belong: 0 for a new file, or as far as an earlier one safely got.
  var start: Int64 { get async }
  /// Takes the next bytes. Waits while it's busy, which slows the download down.
  func write(_ data: Data) async throws
  /// Sends what's left. The file appears at its destination once this returns.
  func finish() async throws
  /// Gives up, and removes what was sent.
  func cancel() async
  /// What `DownloadStreams.open` needs to continue this file after an interruption, if the destination can.
  func checkpoint() async -> Data?
}

/// The app's destinations that aren't folders on this device.
public protocol DownloadStreams: Sendable {
  /// Opens a file called `name` at `place`, the destination's own text from `DownloadDestination.stream`. With `resuming`
  /// from an earlier `checkpoint()`, it continues that file where it can, and says where in `start`.
  func open(_ place: String, name: String, size: Int64?, type: String?, resuming: Data?) async throws -> any DownloadStream
  /// What loads files from an address by itself, where `place` can.
  func fetcher(for place: String) -> (any DownloadFetcher)?
  /// The place in words for the person, such as "Backblaze B2 › Films".
  func describe(_ place: String) -> String?
}

/// A destination that loads a file from its address itself, such as Azure's "Put Blob From URL". The bytes then never
/// pass through this device.
public protocol DownloadFetcher: Sendable {
  /// Whether it can take a file of this size this way.
  func canFetch(size: Int64?) -> Bool
  /// Has the destination load `url` into a file called `name`. Only public addresses that need no sign-in are handed over.
  func fetch(_ url: URL, name: String, size: Int64?, into place: String, progress: @escaping @Sendable (Int64) -> Void) async throws
    -> DownloadFetched
  /// Takes away a file that `fetch` loaded into `place` and that turned out not to match its checksum, so that no wrong file
  /// stays where the person would take it for the right one. It does what it can; what it can't do goes unsaid.
  func remove(_ fetched: DownloadFetched, from place: String) async
}

/// What a destination that loaded a file by itself says about it.
public struct DownloadFetched: Sendable, Hashable {
  /// Checksums the service worked out itself, which are compared with the expected ones.
  public var digests: [DownloadDigest]
  /// Where it ended up, in the destination's words.
  public var place: String?
  public var size: Int64?
  /// The file, in the destination's own terms, such as its path there, for `DownloadFetcher.remove`.
  public var file: String?

  public init(digests: [DownloadDigest] = [], place: String? = nil, size: Int64? = nil, file: String? = nil) {
    self.digests = digests
    self.place = place
    self.size = size
    self.file = file
  }
}

// MARK: Servers that aren't web servers

/// What a server other than a web server says about a file.
public struct DownloadSourceFile: Sendable, Hashable {
  public var size: Int64?
  /// Something that changes whenever the file does, such as its modification time with its size. Parts are only joined
  /// while it stays the same.
  public var fingerprint: String?
  public var name: String?
  public var type: String?
  /// Whether it can start reading anywhere in the file, which several connections and continuing need.
  public var readsFromAnywhere: Bool

  public init(size: Int64?, fingerprint: String? = nil, name: String? = nil, type: String? = nil, readsFromAnywhere: Bool = true) {
    self.size = size
    self.fingerprint = fingerprint
    self.name = name
    self.type = type
    self.readsFromAnywhere = readsFromAnywhere
  }
}

/// A server that isn't a web server, such as SFTP or FTP through CloudStorage. The app registers one for each kind of
/// address (`DownloadEngine.Configuration.sources`), and mirrors with such addresses are loaded through it.
public protocol DownloadSource: Sendable {
  /// What the file at `url` is.
  func describe(_ url: URL) async throws -> DownloadSourceFile
  /// Reads the file at `url` from `offset` on, `count` bytes or to its end, and hands the bytes over in order. `deliver`
  /// returns false when no more are wanted. Throws `DownloadError.changed` if the file isn't the one with `fingerprint`.
  func read(_ url: URL, from offset: Int64, count: Int64?, fingerprint: String?, into deliver: @escaping @Sendable (Data) async throws -> Bool)
    async throws
  /// How many connections to one server make sense at most.
  var connectionsPerServer: Int { get }
}

/// Asks for a new address when a link has expired: from the page it came from, or from the person. Nil if there's none.
/// The download only goes on with it if the new address has the same file.
public typealias DownloadLinkRenewal = @Sendable (DownloadID, URL) async -> URL?

extension Duration {
  /// The length in seconds, for arithmetic.
  var inSeconds: Double { Double(components.seconds) + Double(components.attoseconds) / 1e18 }
}
