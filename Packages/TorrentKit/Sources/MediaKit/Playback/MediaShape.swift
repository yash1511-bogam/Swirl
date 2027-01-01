#if os(macOS)
import Foundation
import VideoToolbox

/// What's in a film or song, as FFmpeg describes it.
public struct MediaShape: Codable, Sendable, Equatable {
  public struct Track: Codable, Sendable, Equatable {
    var index: Int
    var codec: String
    /// How its colours are stored, such as "yuv420p10le".
    var pixels = ""
    var isDefault = false
  }
  var duration: Double?
  var pictures: [Track] = []
  var sounds: [Track] = []

  init(duration: Double? = nil, pictures: [Track] = [], sounds: [Track] = []) {
    self.duration = duration
    self.pictures = pictures
    self.sounds = sounds
  }

  /// Reads what `ffmpeg -i` writes about a file.
  init(description: String) {
    for line in description.split(whereSeparator: \.isNewline) {
      if duration == nil, let match = line.firstMatch(of: /^\s*Duration: (\d+):(\d+):(\d+(?:\.\d+)?)/) {
        let length = (Double(match.1) ?? 0) * 3600 + (Double(match.2) ?? 0) * 60 + (Double(match.3) ?? 0)
        if Self.isLength(length) { duration = length }
      }
      guard let match = line.firstMatch(of: /^\s*Stream #0:(\d+)[^ ]*: (Video|Audio): ([A-Za-z0-9_]+)(.*)$/), let index = Int(match.1) else { continue }
      let rest = String(match.4)
      var track = Track(index: index, codec: String(match.3), isDefault: rest.contains("(default)"))
      if match.2 == "Audio" { sounds.append(track) } else if !rest.contains("(attached pic)") {
        track.pixels = rest.firstMatch(of: /, ((?:yuv|nv|p0|gray|rgb|bgr|gbr)[a-z0-9]*)/).map { String($0.1) } ?? ""
        pictures.append(track)
      }
    }
  }

  /// Whether something can be this long, in seconds. Files can claim any length, and it's cut into parts of a few seconds.
  static func isLength(_ seconds: Double) -> Bool { seconds > 0 && seconds < 60 * 24 * 60 * 60 }

  /// Kinds of files that hold films and songs. Left out are lists that lead to other files, which the player never needs.
  static let formats = [
    "matroska,webm", "mov,mp4,m4a,3gp,3g2,mj2", "avi", "asf", "asf_o", "flv", "live_flv", "mpegts", "mpeg", "mpegvideo", "m4v", "h264", "hevc", "av1", "obu",
    "ivf", "vc1", "ogg", "mp3", "aac", "ac3", "eac3", "dts", "dtshd", "truehd", "flac", "wav", "w64", "aiff", "caf", "au", "amr", "ape", "tta", "wv", "tak", "mpc",
    "mpc8", "rm", "dv", "mjpeg", "mxf", "nut", "gif", "xwma",
  ].joined(separator: ",")

  /// What FFmpeg may open for the player: something that the app itself serves, and nothing that this leads to.
  static let input = ["-protocol_whitelist", "http,tcp", "-format_whitelist", formats]

  var picture: Track? { pictures.first(where: \.isDefault) ?? pictures.first }
  var sound: Track? { sounds.first(where: \.isDefault) ?? sounds.first }
}

/// How a file that Apple's player can't open is given to it.
public struct PlaybackPlan: Codable, Sendable, Equatable {
  public enum Work: String, Codable, Sendable {
    /// The same picture or sound, in a wrapper the player knows.
    case keep
    /// Decoded and encoded again, because no Apple device can play it.
    case convert
  }
  var picture: Int?
  var sound: Int?
  public internal(set) var pictureWork = Work.keep
  public internal(set) var soundWork = Work.keep
  /// Stored with more than 8 bits for each colour.
  var isDeep = false
  var codec = ""

  /// The same with everything converted, for when the player turns out not to take it as it is.
  public var converted: PlaybackPlan {
    var plan = self
    plan.pictureWork = .convert
    plan.soundWork = .convert
    return plan
  }

  /// Whether something has to be converted, which people are asked about first.
  public var converts: Bool { picture != nil && pictureWork == .convert || sound != nil && soundWork == .convert }

  /// Nil if there's nothing to play in it.
  /// - Parameter decodes: Whether this Mac has what AV1 needs, which only newer ones do.
  public init?(_ shape: MediaShape, decodes: (CMVideoCodecType) -> Bool = VTIsHardwareDecodeSupported) {
    guard shape.picture != nil || shape.sound != nil else { return nil }
    if let track = shape.picture {
      picture = track.index
      codec = track.codec
      isDeep = track.pixels.contains("10") || track.pixels.contains("12")
      // Macs decode these in hardware, but only with the usual way of storing colours.
      let isUsual = track.pixels.isEmpty || track.pixels.hasPrefix("yuv420p") || track.pixels.hasPrefix("yuvj420p")
      pictureWork =
        switch track.codec {
        case "h264" where isUsual && !isDeep: .keep
        case "hevc" where isUsual && !track.pixels.contains("12"): .keep
        case "vp9" where isUsual && !track.pixels.contains("12"): .keep
        case "av1" where isUsual && !track.pixels.contains("12") && decodes(kCMVideoCodecType_AV1): .keep
        default: .convert
        }
    }
    if let track = shape.sound {
      sound = track.index
      // With a converted picture they begin at the same moment only if both are converted.
      soundWork = pictureWork == .keep && ["aac", "ac3", "eac3", "alac", "flac", "opus"].contains(track.codec) ? .keep : .convert
    }
  }
}

/// A part of a file for the player: from one place on, for as long as it keeps reading.
public struct PlaybackJob: Codable, Sendable {
  public var id: String
  /// On this Mac: a cloud file or a torrent on its way through the app.
  public var address: URL
  public var plan: PlaybackPlan
  /// In seconds.
  var start: Double
  /// Where converted pictures have to be able to start.
  var step: Double
  /// A paired device's quality (`PlaybackFit`), by its name, when it's converted for one rather than for this Mac's player.
  var fit: String? = nil

  /// Added to every time, because the first pictures of a film can be stored with times a little before zero.
  static let lead = 1.0

  /// Only what the app itself serves on this Mac is read.
  var isLocal: Bool { address.scheme == "http" && address.host() == "127.0.0.1" }

  var arguments: [String] {
    if let fit = fit.flatMap(PlaybackFit.named) { return arguments(fitting: fit) }
    var result = ["-hide_banner", "-loglevel", "error", "-nostdin"]
    if plan.picture != nil, plan.pictureWork == .convert { result += ["-hwaccel", "videotoolbox"] }
    // A moment later than asked for, so that rounding never leaves out the picture right there.
    // Kept pictures begin where one can start on its own, and the sound has to begin with them.
    if plan.picture != nil, plan.pictureWork == .keep { result += ["-noaccurate_seek"] }
    if start > 0 { result += ["-ss", String(format: "%.3f", plan.pictureWork == .keep && plan.picture != nil ? start + 0.01 : start)] }
    result += MediaShape.input + ["-copyts", "-start_at_zero", "-i", address.absoluteString, "-sn", "-dn", "-map_metadata", "-1", "-map_chapters", "-1"]
    if let picture = plan.picture {
      result += ["-map", "0:\(picture)"]
      switch plan.pictureWork {
      case .keep: result += ["-c:v", "copy"] + (plan.codec == "hevc" ? ["-tag:v", "hvc1"] : [])
      case .convert:
        result += plan.isDeep
          ? ["-c:v", "hevc_videotoolbox", "-profile:v", "main10", "-pix_fmt", "p010le", "-tag:v", "hvc1"]
          : ["-c:v", "h264_videotoolbox", "-profile:v", "high", "-pix_fmt", "yuv420p"]
        result += ["-q:v", "65", "-bf", "0", "-allow_sw", "1", "-force_key_frames", "expr:gte(t,\(String(format: "%.3f", start))+n_forced*\(step))"]
      }
    }
    if let sound = plan.sound {
      result += ["-map", "0:\(sound)"] + (plan.soundWork == .keep ? ["-c:a", "copy"] : ["-c:a", "aac", "-b:a", "256k"])
    }
    // Pieces of a second at most, which also begin with every picture that can start on its own, and say when they're shown.
    return result + [
      "-strict", "-2", "-max_muxing_queue_size", "4096", "-output_ts_offset", "\(Self.lead)", "-avoid_negative_ts", "disabled", "-use_editlist", "0",
      "-movflags", "frag_keyframe+empty_moov+delay_moov+default_base_moof+frag_discont", "-frag_duration", plan.picture == nil ? "100000" : "1000000", "-f", "mp4", "pipe:1",
    ]
  }
}
#endif
