#if os(macOS)
import Foundation

/// A quality that a paired device asks this Mac for while it plays one of the Mac's files (Docs/REMOTE.md, "Converting while it
/// plays"): the names, sizes and rates of Swirl Server's (`ConversionProfile` in Server/Sources/ServerCore/Conversions.swift),
/// made with the Mac's own encoder. App/Integration/Remote/MacConverter.swift starts it through the media service.
public struct PlaybackFit: Sendable, Hashable {
  /// What devices ask for, such as "720p".
  public let name: String
  /// The picture's greatest height, or nil for sound only.
  public let height: Int?
  /// In kilobits a second.
  let pictureRate: Int
  let soundRate: Int

  public static let all = [
    PlaybackFit(name: "1080p", height: 1080, pictureRate: 6_000, soundRate: 160),
    PlaybackFit(name: "720p", height: 720, pictureRate: 3_000, soundRate: 128),
    PlaybackFit(name: "480p", height: 480, pictureRate: 1_200, soundRate: 96),
    PlaybackFit(name: "audio", height: nil, pictureRate: 0, soundRate: 160),
  ]

  public static func named(_ name: String) -> PlaybackFit? { all.first { $0.name == name } }

  /// The latest point to start from, two days, as Swirl Server takes it.
  static let latestStart = 172_800.0
  /// How often a picture that can start on its own comes, in seconds, so that every part of a device's playlist begins with one.
  static let step = 2.0
}

extension PlaybackJob {
  /// Converts what the engine serves on this Mac for a paired device, from `start` seconds into the film, which becomes the
  /// converted stream's own time 0. Nil when the film has nothing that the quality keeps, such as sound only from a film without sound.
  public init?(converting address: URL, _ shape: MediaShape, to fit: PlaybackFit, from start: Double) {
    guard var plan = PlaybackPlan(shape)?.converted else { return nil }
    if fit.height == nil { plan.picture = nil }
    guard plan.picture != nil || plan.sound != nil else { return nil }
    let start = start.isFinite ? min(max(start, 0), PlaybackFit.latestStart) : 0
    self.init(id: UUID().uuidString, address: address, plan: plan, start: start, step: PlaybackFit.step, fit: fit.name)
  }

  /// A device's quality is one of those that exist, whoever asks for it.
  var hasKnownFit: Bool { fit.map { PlaybackFit.named($0) != nil } ?? true }

  /// FFmpeg's arguments for a device's quality: Swirl Server's (`ConversionProfile.arguments`), with the Mac's encoder for the
  /// picture. Its time begins at `start`, a picture that can start on its own comes every two seconds, and sound alone comes in
  /// pieces of two seconds, so that what's converted reaches the device in small steps (RemoteKit's ConvertedParts.swift).
  func arguments(fitting fit: PlaybackFit) -> [String] {
    let picture = fit.height == nil ? nil : plan.picture
    var result = ["-hide_banner", "-loglevel", "error", "-nostdin"]
    if picture != nil { result += ["-hwaccel", "videotoolbox"] }
    if start > 0 { result += ["-ss", String(format: "%.3f", start)] }
    result += MediaShape.input + ["-i", address.absoluteString, "-sn", "-dn", "-map_metadata", "-1", "-map_chapters", "-1"]
    if let picture, let height = fit.height {
      let rate = "\(fit.pictureRate)k"
      result += [
        "-map", "0:\(picture)", "-c:v", "h264_videotoolbox", "-profile:v", "high", "-pix_fmt", "yuv420p", "-vf", "scale=-2:min(\(height)\\,ih)",
        "-b:v", rate, "-maxrate", rate, "-bufsize", rate, "-bf", "0", "-allow_sw", "1", "-g", "48", "-force_key_frames", "expr:gte(t,n_forced*2)",
      ]
    }
    if let sound = plan.sound { result += ["-map", "0:\(sound)", "-c:a", "aac", "-b:a", "\(fit.soundRate)k", "-ac", "2"] }
    if picture == nil { result += ["-vn", "-frag_duration", "2000000"] }
    return result + ["-movflags", "frag_keyframe+empty_moov+default_base_moof", "-f", "mp4", "pipe:1"]
  }
}

extension MediaShape {
  /// The film's whole length in seconds, when the file says it.
  public var length: Double? { duration }
}
#endif
