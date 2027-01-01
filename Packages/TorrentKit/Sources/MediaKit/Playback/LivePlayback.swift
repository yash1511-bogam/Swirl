#if os(macOS)
import Foundation
import Network
import NetworkRoute
import Synchronization

/// Lets Apple's player play a file it can't open, such as an MKV. FFmpeg takes the picture and sound out of it and puts them into
/// a wrapper the player knows, a few seconds at a time and only a little ahead of what's being watched. The player gets it as a
/// playlist with the whole length, so it can skip anywhere. The file isn't changed, and nothing is saved.
public actor LivePlayback {
  /// Starts FFmpeg and returns what it writes.
  public typealias Open = @Sendable (PlaybackJob) async throws -> FileHandle
  public typealias Close = @Sendable (String) -> Void

  /// About how long a part is, in seconds.
  static let step = 6.0
  private static let ahead = 3
  /// As much as is kept in memory, unless a single part needs more.
  private static let capacity = 96 * 1_048_576

  private let source: URL
  private let shape: MediaShape
  private let plan: PlaybackPlan
  private let open: Open
  private let close: Close
  /// The random part of its addresses, for this film only.
  private let key = LocalSecret.random()

  private var server: LocalServer?
  private var cuts: [Double] = []
  private var duration = 0.0
  private var followsKeyframes = false
  /// Without a list of where pictures can start, nobody knows how to get to the middle. It's then read from the start, which is
  /// slow for skipping in a large file, but right.
  private var canSkip = true
  private var beginning: Data?
  private var parts: [Int: Data] = [:]
  /// What the player asked for last, and what's being made.
  private var wanted = 0
  private var next = 0
  private var run: (id: String, task: Task<Void, Never>)?
  private var waiting: [Int: [CheckedContinuation<Data?, Never>]] = [:]
  private var pause: CheckedContinuation<Void, Never>?
  public private(set) var problem: MediaError?

  public init(_ source: URL, _ shape: MediaShape, _ plan: PlaybackPlan, open: @escaping Open, close: @escaping Close) {
    self.source = source
    self.shape = shape
    self.plan = plan
    self.open = open
    self.close = close
  }

  /// Returns an address for the player, once there's something to play.
  public func start() async throws -> URL {
    // Only what the app serves on this Mac, which is all that FFmpeg may read here: nothing goes to the web from this.
    guard source.scheme == "http", source.host() == "127.0.0.1" else { throw MediaError.invalidURL }
    let isKept = plan.picture != nil && plan.pictureWork == .keep
    let index = isKept ? await Self.index(of: source) : nil
    duration = index?.duration ?? shape.duration ?? 0
    guard duration > 0 else { throw MediaError.notStreamable }
    cuts = Self.cuts(index?.keyframes, duration: duration)
    // What's converted gets pictures that can start on their own right where the parts begin.
    followsKeyframes = index != nil || plan.picture != nil && !isKept
    canSkip = index != nil || !isKept
    let server = try await LocalServer { [weak self] in await self?.answer($0) }
    self.server = server
    guard await part(0) != nil, beginning != nil else {
      stop()
      throw problem ?? .notStreamable
    }
    return URL(string: "http://127.0.0.1:\(server.port)/\(key)/index.m3u8")!
  }

  public func stop() {
    endRun()
    server?.stop()
    server = nil
    parts = [:]
  }

  /// When each part begins. Kept pictures can only be cut where one can start on its own.
  static func cuts(_ keyframes: [Double]?, duration: Double) -> [Double] {
    var result = [0.0]
    if let keyframes {
      for time in keyframes where time - result.last! >= step && duration - time >= 1 { result.append(time) }
    } else {
      while duration - result.last! >= step + 1 { result.append(result.last! + step) }
    }
    return result
  }

  static func playlist(cuts: [Double], duration: Double) -> String {
    let lengths = zip(cuts, cuts.dropFirst() + [duration]).map { max($1 - $0, 0.1) }
    var text = "#EXTM3U\n#EXT-X-VERSION:7\n#EXT-X-PLAYLIST-TYPE:VOD\n#EXT-X-TARGETDURATION:\(Int((lengths.max() ?? step).rounded(.up)))\n"
    text += "#EXT-X-MAP:URI=\"begin.mp4\"\n"
    for (index, length) in lengths.enumerated() { text += String(format: "#EXTINF:%.5f,\n%d.m4s\n", length, index) }
    return text + "#EXT-X-ENDLIST\n"
  }

  /// Looking for the list takes a moment. In a torrent it may not have arrived yet, so it's done without after a while.
  private static func index(of source: URL) async -> MatroskaIndex? {
    await withTaskGroup(of: MatroskaIndex?.self) { group in
      group.addTask {
        try? await MatroskaIndex { offset, count in
          var request = URLRequest(url: source, cachePolicy: .reloadIgnoringLocalCacheData)
          request.setValue("bytes=\(offset)-\(offset + Int64(count) - 1)", forHTTPHeaderField: "Range")
          return try await URLSession.shared.data(for: request).0
        }
      }
      group.addTask {
        try? await Task.sleep(for: .seconds(20))
        return nil
      }
      let first = await group.next() ?? nil
      group.cancelAll()
      return first
    }
  }

  // MARK: Answering the player

  private func answer(_ path: String) async -> LocalServer.Answer? {
    let steps = path.split(separator: "/")
    guard steps.count == 2, LocalSecret.same(steps[0], key) else { return nil }
    switch steps[1] {
    case "index.m3u8": return .init(type: "application/vnd.apple.mpegurl", data: Data(Self.playlist(cuts: cuts, duration: duration).utf8))
    case "begin.mp4": return beginning.map { .init(type: "video/mp4", data: $0) }
    default:
      guard let index = Int(steps[1].prefix { $0 != "." }), cuts.indices.contains(index) else { return nil }
      return await part(index).map { .init(type: "video/mp4", data: $0) }
    }
  }

  private func part(_ index: Int) async -> Data? {
    wanted = index
    for old in parts.keys where old < index - 2 || old > index + 2 * Self.ahead { parts[old] = nil }
    if let known = parts[index] {
      resume()
      return known
    }
    // It's coming soon, or FFmpeg starts again from there.
    if run == nil || index < next || index > next + 1 && canSkip { begin(at: index) }
    resume()
    return await withCheckedContinuation { waiting[index, default: []].append($0) }
  }

  // MARK: Making the parts

  private func begin(at index: Int) {
    endRun()
    next = index
    let job = PlaybackJob(id: UUID().uuidString, address: source, plan: plan, start: canSkip ? cuts[index] : 0, step: Self.step)
    run = (job.id, Task { await make(job, from: index) })
  }

  private func endRun() {
    if let run {
      run.task.cancel()
      close(run.id)
    }
    run = nil
    giveUp()
    resume()
  }

  private func giveUp() {
    let all = waiting.values.flatMap { $0 }
    waiting = [:]
    for one in all { one.resume(returning: nil) }
  }

  private func make(_ job: PlaybackJob, from index: Int) async {
    do {
      let file = try await open(job)
      defer { try? file.close() }
      let pipe = PipeReader(file)
      var sorter = SegmentSorter(cuts: cuts, followsKeyframes: followsKeyframes, startingAt: index)
      while run?.id == job.id {
        await waitForRoom(job.id)
        guard run?.id == job.id, let data = await pipe.read() else { break }
        guard run?.id == job.id else { return }
        for part in sorter.add(data) { deliver(part.data, at: part.index) }
        if beginning == nil { beginning = sorter.beginning }
        next = sorter.index
      }
      guard run?.id == job.id else { return }
      if let last = sorter.finish() { deliver(last.data, at: last.index) }
    } catch {
      guard run?.id == job.id else { return }
      problem = error as? MediaError ?? .other(error.localizedDescription)
    }
    close(job.id)
    run = nil
    giveUp()
  }

  private func deliver(_ data: Data, at index: Int) {
    parts[index] = data
    for one in waiting.removeValue(forKey: index) ?? [] { one.resume(returning: data) }
    // Ones that were passed over won't come any more.
    for missed in waiting.keys where missed < index { for one in waiting.removeValue(forKey: missed) ?? [] { one.resume(returning: nil) } }
  }

  /// FFmpeg waits while nobody reads what it writes, and with it the file it reads.
  private func waitForRoom(_ id: String) async {
    while run?.id == id, waiting.isEmpty,
      next > wanted + Self.ahead || next > wanted + 1 && parts.values.reduce(0, { $0 + $1.count }) > Self.capacity
    {
      await withCheckedContinuation { pause = $0 }
    }
  }

  private func resume() {
    pause?.resume()
    pause = nil
  }
}

/// Reads what a program writes as it comes, without holding up one of the few threads that Swift's tasks share.
private final class PipeReader: Sendable {
  private let file: FileHandle
  private let queue = DispatchQueue(label: "Swirl.live-playback.pipe", qos: .userInitiated)
  init(_ file: FileHandle) { self.file = file }

  /// Nil at the end.
  func read() async -> Data? {
    await withCheckedContinuation { continuation in
      queue.async { [file] in
        let data = file.availableData
        continuation.resume(returning: data.isEmpty ? nil : data)
      }
    }
  }
}

/// Answers a player on this Mac, and nobody else.
private final class LocalServer: Sendable {
  struct Answer: Sendable {
    var type: String
    var data: Data
  }
  let port: UInt16
  private let listener: NWListener

  init(_ answer: @escaping @Sendable (String) async -> Answer?) async throws {
    let parameters = NWParameters.tcp
    parameters.requiredLocalEndpoint = .hostPort(host: .ipv4(.loopback), port: .any)
    let listener = try NWListener(using: parameters)
    // A player uses a few. Any app on this Mac can connect, also without knowing an address, and whoever keeps guessing waits.
    let open = Mutex(0), guesses = GuessLimit()
    listener.newConnectionHandler = { connection in
      let hasRoom = open.withLock { count in
        guard count < 32 else { return false }
        count += 1
        return true
      }
      guard hasRoom else { return connection.cancel() }
      Task.detached(priority: .userInitiated) {
        await Self.serve(connection, guesses, answer)
        open.withLock { $0 -= 1 }
      }
    }
    let ready = AsyncStream<UInt16?>.makeStream()
    listener.stateUpdateHandler = { [weak listener] state in
      switch state {
      case .ready: ready.continuation.yield(listener?.port?.rawValue)
      case .failed, .cancelled: ready.continuation.yield(nil)
      default: break
      }
    }
    listener.start(queue: DispatchQueue(label: "Swirl.live-playback"))
    var found: UInt16?
    for await value in ready.stream {
      found = value
      break
    }
    guard let found else {
      listener.cancel()
      throw MediaError.notStreamable
    }
    port = found
    self.listener = listener
  }

  func stop() { listener.cancel() }

  private static func serve(_ connection: NWConnection, _ guesses: GuessLimit, _ answer: @Sendable (String) async -> Answer?) async {
    connection.start(queue: DispatchQueue(label: "Swirl.live-playback.connection"))
    defer { connection.cancel() }
    var received = Data()
    let end = Data("\r\n\r\n".utf8)
    while true {
      while received.range(of: end) == nil {
        guard received.count < 16_384, let more = await receive(connection) else { return }
        received += more
      }
      let head = received.range(of: end)!
      let lines = String(decoding: received[..<head.lowerBound], as: UTF8.self).components(separatedBy: "\r\n")
      let request = lines.first?.split(separator: " ") ?? []
      received = Data(received[head.upperBound...])
      // A web page that calls itself this device still sends its own name along.
      let host = lines.dropFirst().first { $0.lowercased().hasPrefix("host:") }?.dropFirst(5).trimmingCharacters(in: .whitespaces) ?? ""
      await guesses.pause()
      var answered: Answer?
      if request.count >= 2 { answered = await answer(String(request[1])) }
      if answered == nil { guesses.wrong() }
      guard host == "127.0.0.1" || host.hasPrefix("127.0.0.1:"), let found = answered else {
        _ = await send(connection, Data("HTTP/1.1 404 Not Found\r\nContent-Length: 0\r\nConnection: close\r\n\r\n".utf8))
        return
      }
      let start = "HTTP/1.1 200 OK\r\nContent-Type: \(found.type)\r\nContent-Length: \(found.data.count)\r\nCache-Control: no-store\r\n\r\n"
      guard await send(connection, Data(start.utf8) + (request[0] == "HEAD" ? Data() : found.data)) else { return }
    }
  }

  private static func receive(_ connection: NWConnection) async -> Data? {
    await withCheckedContinuation { continuation in
      connection.receive(minimumIncompleteLength: 1, maximumLength: 8_192) { data, _, _, _ in
        continuation.resume(returning: data?.isEmpty == false ? data : nil)
      }
    }
  }

  private static func send(_ connection: NWConnection, _ data: Data) async -> Bool {
    await withCheckedContinuation { continuation in
      connection.send(content: data, completion: .contentProcessed { continuation.resume(returning: $0 == nil) })
    }
  }
}
#endif
