import Foundation

/// Something on the server that a paired device plays: a torrent's file while it downloads, a video or song, a file in the
/// cloud. The engine has each at an address on the server itself (127.0.0.1) or as a file there, which no other device can
/// reach, so the server opens a stream for it instead (`RemoteStreams`), and the device reads it in pieces through the
/// connection. Docs/REMOTE.md describes it.
public struct RemoteStreamSource: Sendable, Hashable {
  enum Kind: Sendable, Hashable {
    /// An address on the server itself, split into its folder and its file, since a playlist's parts are next to it.
    case loopback(folder: String, file: String)
    case file(String)
  }

  let kind: Kind

  /// What the engine answered, when only the server can reach it: an address on 127.0.0.1 or ::1, or the path of a file there.
  /// Anything else, such as a website's address, every device can reach by itself, and gives nil.
  public init?(_ address: String) {
    guard !address.isEmpty, address.utf8.count <= 4_096, !address.utf8.contains(0) else { return nil }
    if address.hasPrefix("/") {
      kind = .file(address)
      return
    }
    guard var components = URLComponents(string: address), components.scheme?.lowercased() == "http", components.user == nil,
      components.password == nil, let host = components.host?.lowercased(), ["127.0.0.1", "::1", "[::1]", "localhost"].contains(host)
    else { return nil }
    let path = components.percentEncodedPath
    guard let slash = path.lastIndex(of: "/") else { return nil }
    var file = String(path[path.index(after: slash)...])
    if let query = components.percentEncodedQuery { file += "?" + query }
    components.percentEncodedPath = String(path[...slash])
    components.percentEncodedQuery = nil
    components.fragment = nil
    guard !file.isEmpty, let folder = components.string else { return nil }
    kind = .loopback(folder: folder, file: file)
  }

  init(_ kind: Kind) { self.kind = kind }

  /// The address or path as the engine gave it.
  public var address: String {
    switch kind {
    case .loopback(let folder, let file): folder + file
    case .file(let path): path
    }
  }

  /// The file's own name, for the device's player.
  public var name: String {
    switch kind {
    case .loopback(_, let file):
      let plain = file.split(separator: "?", maxSplits: 1).first.map(String.init) ?? file
      return plain.removingPercentEncoding ?? plain
    case .file(let path): return (path as NSString).lastPathComponent
    }
  }

  /// A playlist names its parts relative to itself, so those may be read too.
  func isPlaylist(type: String?) -> Bool {
    guard case .loopback = kind else { return false }
    return type?.lowercased() == "application/vnd.apple.mpegurl" || name.lowercased().hasSuffix(".m3u8")
  }
}

/// A stream that the server opened for one device.
public struct RemoteStream: Sendable, Hashable {
  /// 16 random bytes in hexadecimal: the stream's name and its secret at once. It only works for the device it was opened for.
  public let id: String
  public let name: String
  public let type: String?

  /// What the device gives its player, `swirl-stream://<id>/<name>`. The app's player reads it through the connection.
  public var link: String {
    let allowed = CharacterSet(charactersIn: "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789-._~")
    return "\(RemoteProtocol.streamScheme)://\(id)/\(name.addingPercentEncoding(withAllowedCharacters: allowed) ?? "file")"
  }

  /// The stream's id in a link the device was given, or nil for any other address.
  public static func id(in link: String) -> String? {
    let prefix = RemoteProtocol.streamScheme + "://"
    guard link.utf8.count <= 4_096, link.lowercased().hasPrefix(prefix) else { return nil }
    let id = link.dropFirst(prefix.count).prefix { $0 != "/" }
    return id.utf8.count == 32 && Data(hex: String(id)) != nil ? id.lowercased() : nil
  }

  var json: JSONValue {
    var members: [String: JSONValue] = ["id": .string(id), "name": .string(name)]
    if let type { members["type"] = .string(type) }
    return .object(members)
  }
}

/// One piece of a stream.
public struct RemoteStreamChunk: Sendable, Hashable {
  public let data: Data
  public let offset: Int64
  /// All of it, when the server knows: a torrent's file has its whole size while it's still arriving.
  public let size: Int64?
  public let type: String?

  public init(data: Data, offset: Int64, size: Int64?, type: String?) {
    self.data = data
    self.offset = offset
    self.size = size
    self.type = type
  }

  init?(_ value: JSONValue) {
    guard let data = value["data"]?.bytesValue, let offset = value["offset"]?.intValue, offset >= 0 else { return nil }
    let size = value["size"]?.intValue.flatMap { $0 >= 0 ? Int64($0) : nil }
    self.init(data: data, offset: Int64(offset), size: size, type: value["type"]?.stringValue.map { Text.clean($0, limit: 128) })
  }

  var json: JSONValue {
    var members: [String: JSONValue] = ["data": JSONValue(bytes: data), "offset": .integer(offset)]
    if let size { members["size"] = .integer(size) }
    if let type { members["type"] = .string(type) }
    return .object(members)
  }
}

/// The streams that the server opened for its devices: each one stands for one address or file of the engine, has a secret
/// of its own, and only the device it was opened for can read it. A device reads at most `chunk` bytes at a time, at most
/// `readsAtOnce` at the same time, and a stream that isn't read for `idleTime` is gone.
public actor RemoteStreams {
  public struct Limits: Sendable, Hashable {
    /// The most bytes one read gives back. Its answer is base64, a third larger, which stays far below every message limit.
    public var chunk = 1 << 20
    public var perDevice = 32
    public var all = 256
    /// Each answer waits in the connection until it's sent, and too much waiting there ends the connection (`RemoteLimits.pending`).
    public var readsAtOnce = 2
    /// A torrent's piece may still have to arrive.
    public var readTime: Duration = .seconds(30)
    public var idleTime: Duration = .seconds(6 * 3_600)

    public init() {}
  }

  /// The methods that the streams answer, rather than the engine.
  public static let methods: Set<String> = ["stream.read", "stream.close"]

  struct Piece: Sendable, Hashable {
    var data: Data
    var size: Int64?
    var type: String?
  }

  /// Reads a range of a source, or of another file of a playlist next to it.
  typealias Reader = @Sendable (_ source: RemoteStreamSource, _ part: String?, _ offset: Int64, _ length: Int, _ time: Duration) async throws -> Piece

  private struct Entry: Sendable {
    let device: UUID
    let source: RemoteStreamSource
    let stream: RemoteStream
    /// The method that opened it, which decides what the engine is told when it ends.
    let opener: String
    var lastUse: Date
  }

  public nonisolated let limits: Limits
  private let now: @Sendable () -> Date
  private let reader: Reader
  private var entries: [String: Entry] = [:]
  private var reading: [UUID: Int] = [:]

  public init(limits: Limits = Limits(), now: @escaping @Sendable () -> Date = { Date() }) {
    self.init(limits: limits, now: now, reader: StreamReading.read)
  }

  init(limits: Limits, now: @escaping @Sendable () -> Date, reader: @escaping Reader) {
    self.limits = limits
    self.now = now
    self.reader = reader
  }

  public var count: Int { entries.count }

  /// Opens a stream that only this device can read. The same source again, such as when a player opens it once more, keeps its stream.
  public func open(_ source: RemoteStreamSource, name: String, type: String?, opener: String, for device: UUID) -> RemoteStream {
    sweep()
    let time = now()
    if let found = entries.first(where: { $0.value.device == device && $0.value.source == source }) {
      entries[found.key]?.lastUse = time
      return found.value.stream
    }
    let mine = entries.filter { $0.value.device == device }
    if mine.count >= limits.perDevice, let oldest = mine.min(by: { $0.value.lastUse < $1.value.lastUse }) { entries[oldest.key] = nil }
    if entries.count >= limits.all, let oldest = entries.min(by: { $0.value.lastUse < $1.value.lastUse }) { entries[oldest.key] = nil }
    let cleanType = type.map { Text.clean($0, limit: 128) }.flatMap { $0.isEmpty ? nil : $0 }
    let stream = RemoteStream(id: Data.random(16).hex, name: Text.clean(name, limit: 255), type: cleanType)
    entries[stream.id] = Entry(device: device, source: source, stream: stream, opener: opener, lastUse: time)
    return stream
  }

  /// What a stream of this device stands for, and the method that opened it.
  public func source(of id: String, for device: UUID) -> (source: RemoteStreamSource, opener: String)? {
    guard let entry = entries[id.lowercased()], entry.device == device else { return nil }
    return (entry.source, entry.opener)
  }

  public func close(_ id: String, for device: UUID) {
    let id = id.lowercased()
    if entries[id]?.device == device { entries[id] = nil }
  }

  /// Forgets the streams of all other devices, such as those that aren't paired any more, and says what each one stood for and
  /// which method opened it.
  @discardableResult
  public func keep(only devices: Set<UUID>) -> [(source: RemoteStreamSource, opener: String)] {
    let gone = entries.values.filter { !devices.contains($0.device) }
    entries = entries.filter { devices.contains($0.value.device) }
    return gone.map { (source: $0.source, opener: $0.opener) }
  }

  /// Reads a piece of a stream of this device.
  /// - Parameter part: Another file of a playlist, next to it, or nil for the stream's own file.
  public func read(_ id: String, part: String?, offset: Int64, length: Int, for device: UUID) async throws -> RemoteStreamChunk {
    sweep()
    let id = id.lowercased()
    // Another device's stream looks the same as one that isn't there.
    guard let entry = entries[id], entry.device == device else { throw Self.gone }
    guard offset >= 0, offset <= 1 << 53 else { throw RemoteError.invalidArgument("offset") }
    guard length > 0 else { throw RemoteError.invalidArgument("length") }
    let part = try Self.check(part, of: entry.source, type: entry.stream.type)
    guard reading[device, default: 0] < limits.readsAtOnce else { throw RemoteError.busy }
    reading[device, default: 0] += 1
    defer {
      let left = reading[device, default: 1] - 1
      reading[device] = left > 0 ? left : nil
    }
    entries[id]?.lastUse = now()
    let piece = try await reader(entry.source, part, offset, min(length, limits.chunk), limits.readTime)
    entries[id]?.lastUse = now()
    let type = part == nil ? entry.stream.type ?? piece.type : piece.type
    return RemoteStreamChunk(data: Data(piece.data.prefix(limits.chunk)), offset: offset, size: piece.size, type: type)
  }

  /// The words for a stream that isn't there, which the device shows.
  static var gone: RemoteFailure {
    RemoteFailure(code: "notFound", message: String(localized: "This video or file isn’t playing any more. Start it again."))
  }

  /// A part has to be one plain name, of a playlist's stream.
  static func check(_ part: String?, of source: RemoteStreamSource, type: String?) throws -> String? {
    guard let part, !part.isEmpty else { return nil }
    guard source.isPlaylist(type: type), part.utf8.count <= 255, part != ".", part != "..",
      part.utf8.allSatisfy({ (0x30...0x39).contains($0) || (0x41...0x5A).contains($0) || (0x61...0x7A).contains($0) || [0x2D, 0x2E, 0x5F, 0x7E].contains($0) })
    else { throw RemoteError.invalidArgument("part") }
    return part
  }

  private func sweep() {
    let time = now(), idle = limits.idleTime.timeInterval
    entries = entries.filter { time.timeIntervalSince($0.value.lastUse) < idle }
  }
}

/// How a piece is read: a file at once, an address on the server itself with a range, and never more than was asked for, however
/// much the other side sends.
enum StreamReading {
  static func read(_ source: RemoteStreamSource, part: String?, offset: Int64, length: Int, time: Duration) async throws -> RemoteStreams.Piece {
    switch source.kind {
    case .file(let path):
      return try await Task.detached(priority: .userInitiated) { try StreamReading.file(path, offset: offset, length: length) }.value
    case .loopback(let folder, let file):
      guard let url = URL(string: folder + (part ?? file)) else { throw RemoteStreams.gone }
      return try await LoopbackRead.read(url, offset: offset, length: length, time: time)
    }
  }

  static func file(_ path: String, offset: Int64, length: Int) throws -> RemoteStreams.Piece {
    let handle: FileHandle
    do {
      handle = try FileHandle(forReadingFrom: URL(filePath: path))
    } catch {
      throw RemoteStreams.gone
    }
    defer { try? handle.close() }
    let size = Int64(try handle.seekToEnd())
    // Past the end there's nothing, which the size tells.
    guard offset < size else { return RemoteStreams.Piece(data: Data(), size: size) }
    try handle.seek(toOffset: UInt64(offset))
    return RemoteStreams.Piece(data: try handle.read(upToCount: length) ?? Data(), size: size)
  }

  /// "bytes 0-1023/4096", "bytes */4096" or "bytes 0-1023/*": where the range starts, and the whole size when it's known.
  static func contentRange(_ text: String?) -> (start: Int64?, size: Int64?)? {
    guard let text = text?.trimmingCharacters(in: .whitespaces), text.utf8.count <= 128, text.lowercased().hasPrefix("bytes ") else { return nil }
    let halves = text.dropFirst(6).split(separator: "/", omittingEmptySubsequences: false)
    guard halves.count == 2 else { return nil }
    var size: Int64?
    if halves[1] != "*" {
      guard let total = number(halves[1]) else { return nil }
      size = total
    }
    if halves[0] == "*" { return (nil, size) }
    let ends = halves[0].split(separator: "-", omittingEmptySubsequences: false)
    guard ends.count == 2, let start = number(ends[0]), let end = number(ends[1]), end >= start else { return nil }
    if let size, end >= size { return nil }
    return (start, size)
  }

  /// Digits only, as HTTP writes them.
  private static func number(_ text: Substring) -> Int64? {
    guard !text.isEmpty, text.utf8.count <= 18, text.utf8.allSatisfy({ (0x30...0x39).contains($0) }) else { return nil }
    return Int64(text)
  }
}

/// One range of an address on the server itself. URLSession hands the body over as it arrives, so no more than `limit` bytes
/// are ever kept, and the request ends once they're there.
final class LoopbackRead: NSObject, URLSessionDataDelegate, @unchecked Sendable {
  // Everything below is behind `lock`: the session's queue and the reading task both use it.
  private let lock = NSLock()
  private let limit: Int
  private var data = Data()
  private var task: URLSessionDataTask?
  private var continuation: CheckedContinuation<Void, any Error>?
  /// Set once the read is over, with what ended it early, such as a cancelled task.
  private var ending: (any Error)?
  private var isOver = false

  private init(limit: Int) { self.limit = limit }

  static func read(_ url: URL, offset: Int64, length: Int, time: Duration) async throws -> RemoteStreams.Piece {
    var request = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: time.timeInterval)
    request.setValue("bytes=\(offset)-\(offset + Int64(length) - 1)", forHTTPHeaderField: "Range")
    let configuration = URLSessionConfiguration.ephemeral
    configuration.urlCache = nil
    configuration.timeoutIntervalForResource = time.timeInterval
    let reader = LoopbackRead(limit: length)
    let session = URLSession(configuration: configuration, delegate: reader, delegateQueue: nil)
    defer { session.invalidateAndCancel() }
    let response = try await reader.run(session.dataTask(with: request))
    let body = reader.body
    switch response.statusCode {
    case 206:
      guard let range = StreamReading.contentRange(response.value(forHTTPHeaderField: "Content-Range")), range.start == offset else {
        throw RemoteError.invalidMessage
      }
      return RemoteStreams.Piece(data: body, size: range.size, type: type(response))
    case 200:
      // A server that doesn't know ranges sends everything from the start, which is only right for the first piece.
      guard offset == 0 else { throw RemoteError.invalidMessage }
      let size = response.expectedContentLength >= 0 ? response.expectedContentLength : nil
      return RemoteStreams.Piece(data: body, size: size, type: type(response))
    case 416:
      return RemoteStreams.Piece(data: Data(), size: StreamReading.contentRange(response.value(forHTTPHeaderField: "Content-Range"))?.size, type: nil)
    case 404, 410:
      throw RemoteStreams.gone
    default:
      throw RemoteFailure(code: "failed", message: HTTPURLResponse.localizedString(forStatusCode: response.statusCode))
    }
  }

  private static func type(_ response: HTTPURLResponse) -> String? {
    response.value(forHTTPHeaderField: "Content-Type").map { Text.clean($0, limit: 128) }.flatMap { $0.isEmpty ? nil : $0 }
  }

  /// Runs the request until its body is complete, `limit` bytes arrived, it failed, or the reading task was cancelled.
  private func run(_ task: URLSessionDataTask) async throws -> HTTPURLResponse {
    lock.withLock { self.task = task }
    try await withTaskCancellationHandler {
      try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, any Error>) in
        let early: (any Error)? = lock.withLock {
          if isOver { return ending ?? CancellationError() }
          self.continuation = continuation
          return nil
        }
        if let early { return continuation.resume(throwing: early) }
        task.resume()
      }
    } onCancel: {
      self.finish(CancellationError())
    }
    guard let response = lock.withLock({ self.task?.response }) as? HTTPURLResponse else { throw RemoteError.invalidMessage }
    return response
  }

  private var body: Data { lock.withLock { data } }

  /// Ends the read once: with the body so far, or with an error, which also stops the request.
  private func finish(_ error: (any Error)?) {
    let (waiting, task): (CheckedContinuation<Void, any Error>?, URLSessionDataTask?) = lock.withLock {
      if isOver { return (nil, nil) }
      isOver = true
      ending = error
      defer { continuation = nil }
      return (continuation, self.task)
    }
    task?.cancel()
    guard let waiting else { return }
    if let error { waiting.resume(throwing: error) } else { waiting.resume() }
  }

  func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive data: Data) {
    let isFull = lock.withLock { () -> Bool in
      guard !isOver else { return false }
      let room = limit - self.data.count
      if room > 0 { self.data.append(data.prefix(room)) }
      return self.data.count >= limit
    }
    if isFull { finish(nil) }
  }

  func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: (any Error)?) {
    finish(error.map { RemoteError.unreachable($0.localizedDescription) })
  }
}

extension RemoteConnection {
  /// Reads a piece of a stream that a playing method opened (`swirl-stream://…`), for the app's player.
  /// - Parameter part: Another file of a playlist, as the playlist names it.
  public func read(stream id: String, part: String? = nil, offset: Int64, length: Int = 1 << 20) async throws -> RemoteStreamChunk {
    try Self.chunk(await call("stream.read", StreamReading.arguments(id, part, offset, length)), offset: offset, length: length)
  }

  static func chunk(_ value: JSONValue, offset: Int64, length: Int) throws -> RemoteStreamChunk {
    // A server that sends another piece than the one asked for, or more of it, isn't believed.
    guard let chunk = RemoteStreamChunk(value), chunk.offset == offset, chunk.data.count <= length else { throw RemoteError.invalidMessage }
    return chunk
  }
}

extension RemoteClient {
  /// Reads a piece of a stream through the connection that's open now (see `RemoteConnection.read(stream:part:offset:length:)`).
  public func read(stream id: String, part: String? = nil, offset: Int64, length: Int = 1 << 20) async throws -> RemoteStreamChunk {
    try RemoteConnection.chunk(await call("stream.read", StreamReading.arguments(id, part, offset, length)), offset: offset, length: length)
  }
}

extension StreamReading {
  static func arguments(_ id: String, _ part: String?, _ offset: Int64, _ length: Int) -> JSONValue {
    var members: [String: JSONValue] = ["id": .string(id), "offset": .integer(offset), "length": .integer(Int64(length))]
    if let part { members["part"] = .string(part) }
    return .object(members)
  }
}
