import CloudStorage
import Foundation
import Observation
import RemoteKit
import RemoteModel
import TorrentEngine

/// A quality that a paired server converts to while it plays, by its name there, as Swirl Server's web page offers them.
struct ServerQuality: Hashable, Sendable, Identifiable {
  let name: String
  var id: String { name }
  var isAudio: Bool { name == "audio" }
  /// What the quality menus say: "720p", or "Audio".
  var title: String { isAudio ? String(localized: "Audio") : name }

  /// The usual choice, as on the web page: 720p where there is one, and sound only for music.
  static func usual(among qualities: [ServerQuality], isAudio: Bool) -> ServerQuality? {
    if isAudio { return qualities.first { $0.isAudio } }
    return qualities.first { $0.name == "720p" } ?? qualities.first { !$0.isAudio }
  }
}

/// What one of the server's files plays from while the server converts it.
struct ServerConvertedPlay: Sendable, Hashable {
  let address: URL
  let quality: ServerQuality
  /// Where the converted stream begins in the film, in seconds: its own time 0.
  let start: Double
  /// The film's whole length, when the server knows it.
  let length: Double?
}

extension ServerMirror {
  /// The qualities the server converts to for this device: none where it can't, such as without FFmpeg or in an earlier version.
  func conversionQualities() async -> [ServerQuality] {
    guard link.allows(RemoteConversionRequest.offers), let answer = try? await call(RemoteConversionRequest.offers) else { return [] }
    return RemoteConversionRequest.profiles(in: answer).map(ServerQuality.init(name:))
  }

  /// Plays one of the server's files as the server converts it from `start` seconds: the method that plays it as it is, with
  /// `convert` and `start` (Docs/REMOTE.md, "Converting while it plays"). The address plays a playlist that grows, which
  /// `stopPlaying` lets go of here and there.
  func convertedPlayback(_ method: String, _ arguments: [String: JSONValue], quality: ServerQuality, from start: Double) async throws -> ServerConvertedPlay {
    let request = RemoteConversionRequest(profile: quality.name, start: start)
    let answer = try await call(method, arguments.merging(request.arguments) { _, new in new })
    let address = try await playback(answer: answer, size: nil)
    let about = answer["conversion"]
    let length = about?["length"]?.doubleValue.flatMap { $0.isFinite && $0 > 0 && $0 <= RemoteConversionRequest.latestStart ? $0 : nil }
    let began = about?["start"]?.doubleValue.flatMap { $0.isFinite && $0 >= 0 && $0 <= RemoteConversionRequest.latestStart ? $0 : nil }
    return ServerConvertedPlay(address: address, quality: quality, start: began ?? request.start, length: length)
  }
}

/// How a player plays one of a paired server's files converted: which qualities the server offers, which one plays, and
/// where in the film its stream begins, so that the player shows the film's own time, and seeking outside what's converted
/// starts the server again there. The players keep their own AVPlayer; this only knows the server's side.
@Observable
@MainActor
final class ServerConversion {
  /// What the server converts to, once it said. Empty where it can't.
  private(set) var qualities: [ServerQuality] = []
  private(set) var hasAsked = false
  /// What plays now: nil for the file as it is.
  private(set) var playing: ServerConvertedPlay?
  /// While the server begins to convert, which can take a while for a torrent whose pieces are still on their way.
  private(set) var isStarting = false
  /// The quality that's chosen for converting.
  var choice: ServerQuality?
  @ObservationIgnored private(set) weak var mirror: ServerMirror?
  let method: String
  let arguments: [String: JSONValue]
  let isAudio: Bool
  /// Goes up with every start and stop, so that an answer that comes late is known.
  @ObservationIgnored private var generation = 0

  init(method: String, arguments: [String: JSONValue], isAudio: Bool) {
    self.method = method
    self.arguments = arguments
    self.isAudio = isAudio
  }

  /// For a torrent's file, a video or song, or a file of one of the server's cloud connections.
  static func torrent(_ id: TorrentID, file: Int, isAudio: Bool = false) -> ServerConversion {
    ServerConversion(method: "torrent.streamURL", arguments: ["id": .string(id.rawValue), "index": .integer(Int64(file))], isAudio: isAudio)
  }

  static func media(_ id: String, isAudio: Bool = false) -> ServerConversion {
    ServerConversion(method: "media.playURL", arguments: ["id": .string(id)], isAudio: isAudio)
  }

  static func cloud(_ location: CloudLocation, isAudio: Bool = false) -> ServerConversion {
    ServerConversion(method: "cloud.playURL", arguments: ["id": .string(location.account.uuidString), "path": .string(location.path)], isAudio: isAudio)
  }

  var canConvert: Bool { !qualities.isEmpty }

  /// Asks the server once what it converts to.
  func ask(_ mirror: ServerMirror) async {
    self.mirror = mirror
    guard !hasAsked else { return }
    qualities = await mirror.conversionQualities()
    hasAsked = true
    if choice == nil { choice = ServerQuality.usual(among: qualities, isAudio: isAudio) }
  }

  /// Starts the server's conversion from a point of the film, after letting go of the one before. What the player plays.
  func play(_ quality: ServerQuality, from start: Double) async throws -> ServerConvertedPlay {
    guard let mirror else { throw ServerLinkError.unavailable }
    stop()
    let mine = generation
    choice = quality
    isStarting = true
    defer { if mine == generation { isStarting = false } }
    let made = try await mirror.convertedPlayback(method, arguments, quality: quality, from: start)
    // Another start or a stop came meanwhile: this one's stream is of no use, and the server lets go of it.
    guard mine == generation else {
      mirror.stopPlaying(made.address)
      throw CancellationError()
    }
    playing = made
    return made
  }

  /// Back to the file as it is, or the player closed.
  func stop() {
    generation += 1
    isStarting = false
    guard let playing else { return }
    self.playing = nil
    mirror?.stopPlaying(playing.address)
  }

  /// The film's own time for a time of the converted stream.
  func filmTime(_ seconds: Double) -> Double { (playing?.start ?? 0) + seconds }

  /// Whether a point of the film is in what's converted so far, which reaches `converted` seconds into the stream: there the
  /// player seeks by itself, and elsewhere the server starts again.
  func reaches(_ film: Double, converted: Double) -> Bool {
    guard let playing else { return true }
    return film >= playing.start && film <= playing.start + max(converted - 1, 0)
  }
}
