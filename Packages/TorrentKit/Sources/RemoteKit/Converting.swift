import Foundation

/// What a host converts with, so that a device gets a file of the server in a form and size it plays (Docs/REMOTE.md,
/// "Converting while it plays"). Swirl Server's runs FFmpeg through Swirl's guard, with its limit on how many run at once, and a
/// Mac's the media service's FFmpeg (App/Integration/Remote/MacConverter.swift); a host without one converts nothing, and says so
/// (`stream.conversions`).
public protocol RemoteConverter: Sendable {
  /// The qualities it converts to now, by the names devices send, such as "720p" or "audio". None when it can't.
  func profiles() async -> [String]
  /// Starts converting an address of the engine's on the server itself from `start` seconds, into a fragmented MP4. It refuses
  /// with `RemoteError.busy` while as many conversions run as may.
  func start(_ address: String, profile: String, from start: Double) async throws -> any RemoteConverterRun
}

/// One conversion that runs.
public protocol RemoteConverterRun: Sendable {
  /// The next bytes it wrote, or nil at the end. It waits while they aren't read.
  func read() async -> Data?
  /// The film's whole length in seconds, once the converter knows it.
  func length() async -> Double?
  /// Ends it. It returns once it's over and its place is free for another one.
  func stop() async
}

/// How a device asks for a file converted: `convert` and `start` with a method that plays it (`torrent.streamURL`,
/// `media.playURL`, `cloud.playURL`), as the web page does with its `/play/` address. Converting is playing, so it needs what
/// those need (Rights.swift).
public struct RemoteConversionRequest: Sendable, Hashable {
  /// The method that says what a server converts to, for this device.
  public static let offers = "stream.conversions"
  /// The latest start, two days, as Swirl Server's `/play/` takes it.
  public static let latestStart: Double = 172_800
  /// The argument with which the engine answers a file of its own, such as a finished video, with an address on the server
  /// itself instead of its path, as it does for torrents and files in the cloud: the converter reads addresses, never files.
  /// Only converting sets it, and a device that sends it itself gets nothing it couldn't read anyway.
  public static let forConverting = "forConverting"

  public let profile: String
  /// Where in the film it begins, in seconds: the converted stream's own time 0.
  public let start: Double

  public init(profile: String, start: Double) {
    self.profile = profile
    self.start = Self.clamped(start)
  }

  /// What a call asks for: nil when it doesn't ask to convert. A quality that isn't a plain short name, or a start that isn't a
  /// number, is refused; a start before the beginning or after two days is moved there.
  public init?(_ arguments: JSONValue) throws {
    guard let given = arguments["convert"], given != .null else { return nil }
    guard let profile = given.stringValue, Self.isName(profile) else { throw RemoteError.invalidArgument("convert") }
    var start = 0.0
    if let value = arguments["start"], value != .null {
      guard let seconds = value.doubleValue else { throw RemoteError.invalidArgument("start") }
      start = seconds
    }
    self.init(profile: profile, start: start)
  }

  /// The arguments that ask for it, to add to those of the playing method.
  public var arguments: [String: JSONValue] { ["convert": .string(profile), "start": JSONValue(start)] }

  /// The playing method's own arguments, as the engine gets them: it knows nothing of converting, only that what it plays has to
  /// be at an address on the server (`forConverting`).
  static func engineArguments(_ arguments: JSONValue) -> JSONValue {
    guard case .object(var members) = arguments else { return arguments }
    members["convert"] = nil
    members["start"] = nil
    members[forConverting] = .bool(true)
    return .object(members)
  }

  static func clamped(_ seconds: Double) -> Double {
    guard seconds.isFinite else { return 0 }
    return min(max(seconds, 0), latestStart)
  }

  /// A quality's name: letters and digits, at most 16 of them.
  static func isName(_ text: String) -> Bool {
    !text.isEmpty && text.utf8.count <= 16 && text.utf8.allSatisfy { (0x30...0x39).contains($0) || (0x41...0x5A).contains($0) || (0x61...0x7A).contains($0) }
  }

  /// The qualities in an answer of `stream.conversions`, as far as they're names at all, at most 16 of them.
  public static func profiles(in answer: JSONValue) -> [String] {
    var seen = Set<String>()
    let names = (answer["profiles"]?.arrayValue ?? []).prefix(16).compactMap(\.stringValue).filter { isName($0) && seen.insert($0).inserted }
    return Array(names)
  }

  // MARK: What a device is told

  /// The host has nothing to convert with.
  public static var cantConvert: RemoteFailure {
    RemoteFailure(code: "cantConvert", message: String(localized: "This server can’t convert videos and music."))
  }

  /// What the engine plays isn't on the server yet: a video that plays from its website until it has downloaded.
  public static var stillOnTheWebsite: RemoteFailure {
    RemoteFailure(code: "cantConvert", message: String(localized: "The server can only convert this video once it has downloaded it. Until then, it plays from the website."))
  }

  /// As many conversions run as the server allows.
  public static var busy: RemoteFailure {
    RemoteFailure(code: "busy", message: String(localized: "The server is converting as much as it may at once. Try again once something else stops playing."))
  }

  /// FFmpeg ended without anything to play, such as for a file that isn't a film.
  public static var failed: RemoteFailure {
    RemoteFailure(code: "failed", message: String(localized: "The server couldn’t convert this file."))
  }

  /// Nothing came in time, such as when a torrent's pieces don't arrive.
  public static var tooSlow: RemoteFailure {
    RemoteFailure(code: "timedOut", message: String(localized: "The server couldn’t begin converting in time. Try again in a moment."))
  }
}
