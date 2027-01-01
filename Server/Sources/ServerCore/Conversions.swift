import Foundation

/// How Swirl Server converts a file for another device while it plays (Docs/SERVER.md, "Watching from the server"): FFmpeg reads
/// the engine's own address for it and writes a fragmented MP4 to its standard output, for the web page's `/play/…?convert=` and
/// for the apps' streams (RemoteKit's `RemoteConversion`) alike.
public struct ConversionProfile: Sendable, Hashable {
  /// What devices ask for, such as "720p".
  public let name: String
  /// The picture's greatest height, or nil for sound only.
  public let height: Int?
  public let video: String
  public let audio: String

  public static let all = [
    ConversionProfile(name: "1080p", height: 1080, video: "6M", audio: "160k"),
    ConversionProfile(name: "720p", height: 720, video: "3M", audio: "128k"),
    ConversionProfile(name: "480p", height: 480, video: "1200k", audio: "96k"),
    ConversionProfile(name: "audio", height: nil, video: "", audio: "160k"),
  ]

  public static func named(_ name: String) -> ConversionProfile? { all.first { $0.name == name } }

  /// The latest point to start from: two days, longer than any film.
  public static let latestStart: Double = 172_800

  /// Where to start, in seconds: before the beginning is the beginning, and anything that isn't a time is too.
  public static func start(_ seconds: Double?) -> Double {
    guard let seconds, seconds.isFinite else { return 0 }
    return min(max(seconds, 0), latestStart)
  }

  public var type: String { height == nil ? "audio/mp4" : "video/mp4" }

  /// FFmpeg's arguments, for Swirl's guard to start it with. A picture that can start on its own every two seconds, and for sound
  /// a piece of the MP4 every two seconds, so that what's converted reaches the player in small steps.
  /// - Parameter tellsLength: Messages at the level that says how long the film is (`length(in:)`); otherwise only errors.
  public func arguments(source: String, start: Double, threads: Int, tellsLength: Bool = false) -> [String] {
    var arguments = [
      "-nostdin", "-hide_banner", "-nostats", "-loglevel", tellsLength ? "info" : "error", "-ss", String(format: "%.3f", Self.start(start)), "-i", source,
    ]
    if let height {
      arguments += [
        "-map", "0:v:0?", "-map", "0:a:0?", "-sn", "-dn", "-c:v", "libx264", "-preset", "veryfast", "-crf", "23", "-maxrate", video,
        "-bufsize", video, "-pix_fmt", "yuv420p", "-vf", "scale=-2:min(\(height)\\,ih)", "-g", "48", "-force_key_frames", "expr:gte(t,n_forced*2)",
        "-c:a", "aac", "-b:a", audio, "-ac", "2",
      ]
    } else {
      arguments += ["-map", "0:a:0", "-vn", "-sn", "-dn", "-c:a", "aac", "-b:a", audio, "-ac", "2", "-frag_duration", "2000000"]
    }
    arguments += ["-threads", "\(min(max(threads, 1), 16))", "-movflags", "frag_keyframe+empty_moov+default_base_moof", "-f", "mp4", "pipe:1"]
    return arguments
  }

  /// The film's length in seconds from FFmpeg's messages, whose line for its input says "  Duration: 01:23:45.67, start: …".
  /// The messages also name the file and its tags, so nothing else is taken from them, and they go nowhere. Nil while the line
  /// isn't complete, and when there's none, such as "N/A" for a stream.
  public static func length(in messages: String) -> Double? {
    // At the start of a line with two spaces: the tags of a file are indented further, so none of them can pass for it.
    let marker = "\n  Duration: ", words = "\n" + messages
    guard let found = words.range(of: marker) else { return nil }
    let rest = words[found.upperBound...]
    guard let comma = rest.firstIndex(of: ",") else { return nil }
    let text = rest[..<comma]
    let parts = text.split(separator: ":", omittingEmptySubsequences: false)
    guard text.count <= 16, parts.count == 3, parts.allSatisfy({ !$0.isEmpty && $0.allSatisfy { "0123456789.".contains($0) } }),
      let hours = Int(parts[0]), let minutes = Int(parts[1]), let seconds = Double(parts[2]), minutes < 60, seconds < 60
    else { return nil }
    let total = Double(hours) * 3_600 + Double(minutes) * 60 + seconds
    return total > 0 && total <= latestStart ? total : nil
  }
}
