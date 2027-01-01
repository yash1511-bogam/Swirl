import Foundation

/// A playlist (HLS) and the parts it names next to it, read in pieces from somewhere a player can't go itself, such as a stream
/// that a paired server opened while it's still converting a video (Docs/REMOTE.md, "Playing from the server").
public protocol PlaylistSource: Sendable {
  /// At most `length` bytes of the playlist (`part` nil) or of one part next to it, from `offset`, with how large that file is
  /// where that's known. Past the end there are no bytes.
  func read(part: String?, offset: Int64, length: Int) async throws -> PlaylistPiece
  /// The player is closed: whatever the source holds for it can go.
  func close() async
}

extension PlaylistSource {
  public func close() async {}
}

public struct PlaylistPiece: Sendable {
  public var data: Data
  /// The whole file's size, where it's known.
  public var size: Int64?

  public init(data: Data, size: Int64?) {
    self.data = data
    self.size = size
  }
}

/// Answers a player's requests for one playlist and its parts (`CloudPlayback.address(forPlaylist:from:)`). The playlist is read
/// anew each time it's asked for, since it grows while a video is converted, and parts have ranges, so seeking works.
final class PlaylistReader: Sendable {
  /// What one read asks for, and the most a playlist or a part of unknown size may be.
  static let piece = 1 << 20
  static let mostPlaylist = 4 << 20
  static let mostPart = 64 << 20

  let name: String
  let source: any PlaylistSource

  init(name: String, source: any PlaylistSource) {
    self.name = name
    self.source = source
  }

  static let notFound = Data("HTTP/1.1 404 Not Found\r\nContent-Length: 0\r\nConnection: close\r\n\r\n".utf8)
  /// What isn't there yet, such as a part the server hasn't written: the player asks again.
  static let unavailable = Data("HTTP/1.1 503 Service Unavailable\r\nRetry-After: 2\r\nContent-Length: 0\r\n\r\n".utf8)

  /// A part's name as a playlist names it next to itself: one plain name, as the server takes it (`RemoteStreams.check`).
  static func isPartName(_ name: String) -> Bool {
    !name.isEmpty && name.utf8.count <= 255 && name != "." && name != ".."
      && name.utf8.allSatisfy { (0x30...0x39).contains($0) || (0x41...0x5A).contains($0) || (0x61...0x7A).contains($0) || [0x2D, 0x2E, 0x5F, 0x7E].contains($0) }
  }

  static func type(of part: String) -> String {
    switch URL(filePath: part).pathExtension.lowercased() {
    case "ts": "video/mp2t"
    case "m4s", "mp4", "m4v", "cmfv": "video/mp4"
    case "m4a", "cmfa": "audio/mp4"
    case "aac": "audio/aac"
    case "vtt", "webvtt": "text/vtt"
    case "m3u8": "application/vnd.apple.mpegurl"
    default: "application/octet-stream"
    }
  }

  /// One request, "/<key>/<file>": the playlist itself, or a part next to it. False when the connection should end.
  func answer(_ method: String, _ lines: [String], target: Substring, send: (Data) async -> Bool) async -> Bool {
    let path = target.split(separator: "?", maxSplits: 1, omittingEmptySubsequences: false).first ?? ""
    let pieces = path.split(separator: "/")
    guard pieces.count == 2, let file = String(pieces[1]).removingPercentEncoding else {
      _ = await send(Self.notFound)
      return false
    }
    if file == name { return await playlist(method, send) }
    guard Self.isPartName(file) else {
      _ = await send(Self.notFound)
      return false
    }
    return await part(file, method, lines, send)
  }

  private func playlist(_ method: String, _ send: (Data) async -> Bool) async -> Bool {
    var data = Data()
    while true {
      guard let piece = try? await source.read(part: nil, offset: Int64(data.count), length: Self.piece) else { return await send(Self.unavailable) }
      data.append(piece.data)
      guard data.count <= Self.mostPlaylist else { return await send(Self.unavailable) }
      if piece.data.isEmpty || piece.size.map({ Int64(data.count) >= $0 }) == true { break }
    }
    let head = "HTTP/1.1 200 OK\r\nContent-Type: application/vnd.apple.mpegurl\r\nContent-Length: \(data.count)\r\nCache-Control: no-store\r\n\r\n"
    return await send(Data(head.utf8) + (method == "HEAD" ? Data() : data))
  }

  private func part(_ part: String, _ method: String, _ lines: [String], _ send: (Data) async -> Bool) async -> Bool {
    var start: Int64 = 0, end: Int64?, suffix: Int64?, isRange = false
    if let line = lines.first(where: { $0.lowercased().hasPrefix("range:") }), let match = line.firstMatch(of: /bytes=(\d*)-(\d*)/) {
      if let from = Int64(match.1) {
        start = from
        end = Int64(match.2)
      } else {
        suffix = Int64(match.2)
      }
      isRange = true
    }
    guard var first = try? await source.read(part: part, offset: suffix == nil ? start : 0, length: Self.piece) else { return await send(Self.unavailable) }
    guard let size = first.size else { return await whole(part, method, send) }
    // Nothing of it written yet: the player asks again.
    guard size > 0 else { return await send(Self.unavailable) }
    if let suffix {
      start = max(size - suffix, 0)
      if start > 0 {
        guard let again = try? await source.read(part: part, offset: start, length: Self.piece) else { return await send(Self.unavailable) }
        first = again
      }
    }
    let last = min(end ?? size - 1, size - 1)
    guard start <= last else {
      return await send(Data("HTTP/1.1 416 Range Not Satisfiable\r\nContent-Range: bytes */\(size)\r\nContent-Length: 0\r\n\r\n".utf8))
    }
    var head = "HTTP/1.1 \(isRange ? "206 Partial Content" : "200 OK")\r\nContent-Type: \(Self.type(of: part))\r\nAccept-Ranges: bytes\r\n"
    head += "Content-Length: \(last - start + 1)\r\nCache-Control: no-store\r\n"
    if isRange { head += "Content-Range: bytes \(start)-\(last)/\(size)\r\n" }
    guard await send(Data((head + "\r\n").utf8)) else { return false }
    guard method != "HEAD" else { return true }
    var position = start, data = first.data
    while position <= last {
      if data.isEmpty {
        let wanted = Int(min(Int64(Self.piece), last - position + 1))
        // A part that ends early can't be answered with the length that was promised.
        guard let next = try? await source.read(part: part, offset: position, length: wanted), !next.data.isEmpty else { return false }
        data = next.data
      }
      let count = Int(min(Int64(data.count), last - position + 1))
      guard await send(data.prefix(count)) else { return false }
      position += Int64(count)
      data = Data()
    }
    return true
  }

  /// A part whose size isn't known: read whole from its start, up to a limit, and answered at once.
  private func whole(_ part: String, _ method: String, _ send: (Data) async -> Bool) async -> Bool {
    var data = Data()
    while true {
      guard let next = try? await source.read(part: part, offset: Int64(data.count), length: Self.piece) else { return await send(Self.unavailable) }
      if next.data.isEmpty { break }
      data.append(next.data)
      guard data.count <= Self.mostPart else { return await send(Self.unavailable) }
      if let size = next.size, Int64(data.count) >= size { break }
    }
    let head = "HTTP/1.1 200 OK\r\nContent-Type: \(Self.type(of: part))\r\nContent-Length: \(data.count)\r\nCache-Control: no-store\r\n\r\n"
    return await send(Data(head.utf8) + (method == "HEAD" ? Data() : data))
  }
}
