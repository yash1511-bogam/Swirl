import Foundation

public enum MediaKind: String, Codable, Sendable, CaseIterable { case video, audio }

/// Video containers yt-dlp and FFmpeg can produce.
public enum VideoFormat: String, Codable, Sendable, CaseIterable, Identifiable {
  case mp4, mov, mkv, webm, avi, flv
  /// Whatever the site provides, without converting.
  case original
  public var id: String { rawValue }
}

public enum AudioFormat: String, Codable, Sendable, CaseIterable, Identifiable {
  case mp3, m4a, wav, flac, alac, aac, opus, vorbis
  case original
  public var id: String { rawValue }

  /// Lossless formats keep everything, and the original isn't re-encoded, so neither has a bit rate.
  public var hasBitrate: Bool {
    switch self {
    case .mp3, .m4a, .aac, .opus, .vorbis: true
    case .wav, .flac, .alac, .original: false
    }
  }
}

extension MediaOptions {
  /// The kinds of files that conversions make, from the last step to the first.
  var conversions: [String] {
    guard kind == .audio else { return videoFormat == .original ? [] : [videoFormat.rawValue] }
    switch audioFormat {
    case .alac: return ["m4a"]
    case .aac: return ["aac", "m4a"]
    case .vorbis: return ["ogg"]
    case .original: return ["opus", "ogg", "mp3", "flac", "wav", "aac", "m4a"]
    default: return [audioFormat.rawValue]
    }
  }
}

/// What to download and how to save it.
public struct MediaOptions: Codable, Sendable, Hashable {
  public var kind: MediaKind = .video
  public var videoFormat: VideoFormat = .mp4
  public var audioFormat: AudioFormat = .mp3
  /// The tallest picture to download, or nil for the best there is.
  public var maxHeight: Int?
  /// Kilobits per second, or nil for the best quality.
  public var audioBitrate: Int?
  /// Re-encodes video that QuickTime can't play. Only offered where it makes a difference.
  public var convertsForQuickTime = false

  public init() {}

  public static let audioBitrates = [320, 256, 192, 160, 128, 96, 64]
}

/// What a link offers.
public struct MediaInfo: Codable, Sendable, Equatable {
  public struct Quality: Codable, Sendable, Hashable, Identifiable {
    public var height: Int
    public var fps: Int?
    /// Approximate size including sound, when the site says.
    public var bytes: Int64?
    public var id: Int { height }

    public init(height: Int, fps: Int? = nil, bytes: Int64? = nil) {
      self.height = height
      self.fps = fps
      self.bytes = bytes
    }
  }

  public struct Entry: Codable, Sendable, Hashable {
    public var url: String
    public var title: String?
    public var thumbnail: String?
  }

  public var title: String
  public var author: String?
  public var duration: Double?
  public var thumbnail: String?
  /// Tallest first. Empty for audio-only links, and for videos whose size isn't known.
  public var qualities: [Quality] = []
  public var hasVideo = true
  public var isLive = false
  /// The tallest H.264 version, which plays everywhere and fits MP4, MOV and FLV without converting.
  public var compatibleHeight: Int?
  /// The videos in a playlist. Empty for a single video.
  public var entries: [Entry] = []
  /// Where macOS can play it straight from the site, before it's downloaded. These addresses stop
  /// working after a few hours.
  public var videoStream: String?
  public var audioStream: String?
  /// Names the details the service keeps, so a download that follows can start right away.
  public var lookup: String?

  public init(title: String) { self.title = title }

  /// Whether a choice of quality has an H.264 version at its full size.
  public func isCompatible(maxHeight: Int?) -> Bool {
    guard let compatibleHeight else { return false }
    let tallest = qualities.first { maxHeight == nil || $0.height <= maxHeight! }?.height ?? compatibleHeight
    return compatibleHeight >= tallest
  }
}

/// One download, as the app hands it to the media service.
public struct MediaJob: Codable, Sendable {
  public var id: String
  public var url: String
  public var options: MediaOptions
  /// Whether the chosen quality is H.264 already. See `MediaInfo.isCompatible`.
  public var isCompatible: Bool
  public var bytesPerSecond: Int?
  /// See `MediaInfo.lookup`.
  public var lookup: String?
  /// A paired device that doesn't manage this one added it from afar: the tools may only reach the internet for it
  /// (`MediaWay.current(keepingToTheInternet:)`). Nil for no.
  public var keepsToTheInternet: Bool?

  public init(
    id: String, url: String, options: MediaOptions, isCompatible: Bool, bytesPerSecond: Int? = nil, lookup: String? = nil
  ) {
    self.id = id
    self.url = url
    self.options = options
    self.isCompatible = isCompatible
    self.bytesPerSecond = bytesPerSecond
    self.lookup = lookup
  }
}

/// Progress sent from the media service to the app.
public enum MediaEvent: Codable, Sendable, Equatable {
  case downloading(id: String, MediaProgress)
  /// Merging picture and sound, or changing the format.
  case converting(id: String)
}

public struct MediaProgress: Codable, Sendable, Equatable {
  public var fraction: Double?
  public var receivedBytes: Int64
  public var totalBytes: Int64?
  public var bytesPerSecond: Double
  public var eta: Double?
}

/// Why a download failed. The app turns these into messages in the person's language.
public enum MediaError: Error, Codable, Sendable, Equatable {
  case invalidURL
  case unsupportedSite
  /// A file from another app that nothing can be played from.
  case notMedia
  case unavailable
  case protected
  case needsSignIn
  case network
  /// The app is damaged, or was built without its tools.
  case toolsMissing
  /// It has to be downloaded before it can be played.
  case notStreamable
  case cancelled
  case other(String)
  /// The privacy settings don't let the tools go out now, in their words: what they need, such as the VPN, isn't there,
  /// or they turn it off. Nothing went another way. One that `waits` goes on by itself once the way is there.
  case route(String, waits: Bool)

  /// It passes by itself, such as a lost connection or a VPN that isn't back yet, so it's worth trying again later.
  public var isTemporary: Bool {
    switch self {
    case .network: true
    case .route(_, let waits): waits
    default: false
    }
  }
}
