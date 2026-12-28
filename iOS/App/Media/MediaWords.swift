import Foundation
import MediaKit

// Names and wording for formats, qualities and states, the same as on the Mac.

enum MediaStatus {
  /// The same as `describe`, and shorter ones for where that doesn't fit into a line: first without the sizes, then without words.
  static func choices(_ item: MediaItem) -> [String] {
    var all = [[describe(item)]]
    let percent = item.fraction.map { Format.percent($0) }
    switch item.state {
    case .downloading where item.receivedBytes > 0:
      let rate = item.bytesPerSecond >= 1 ? Format.rate(item.bytesPerSecond) : nil, eta = item.eta.flatMap { $0 >= 1 ? $0 : nil }
      let time = eta.map { String(localized: "\(Format.eta($0)) remaining") }
      all += [[percent, rate, time], [percent, rate, eta.map { Format.eta($0) }], [percent, rate], [percent]].map { $0.compactMap(\.self) }
    case .finished:
      let duration = item.duration.map { MediaFormat.duration($0) }, size = item.totalBytes.map { Format.bytes($0) }
      all += [[duration, MediaFormat.summary(item.options), size], [duration, size], [size ?? duration]].map { $0.compactMap(\.self) }
    case .converting: all += [[String(localized: "Converting…")]]
    case .paused: all += [[String(localized: "Paused"), percent].compactMap(\.self), [String(localized: "Paused")]]
    default: break
    }
    return all.map { $0.joined(separator: " · ") }.reduce(into: []) { if !$1.isEmpty, !$0.contains($1) { $0.append($1) } }
  }

  static func describe(_ item: MediaItem) -> String {
    var parts: [String] = []
    switch item.state {
    case .waiting: parts.append(String(localized: "Waiting"))
    case .downloading:
      guard item.receivedBytes > 0 else { return String(localized: "Preparing…") }
      if let fraction = item.fraction { parts.append(Format.percent(fraction)) }
      parts.append(item.totalBytes.map { String(localized: "\(Format.bytes(item.receivedBytes)) of \(Format.bytes($0))") } ?? Format.bytes(item.receivedBytes))
      if item.bytesPerSecond >= 1 { parts.append(Format.rate(item.bytesPerSecond)) }
      if let eta = item.eta, eta >= 1 { parts.append(String(localized: "\(Format.eta(eta)) remaining")) }
      return parts.joined(separator: " · ")
    case .converting: parts.append(String(localized: "Converting…"))
    case .paused:
      parts.append(String(localized: "Paused"))
      if let fraction = item.fraction { parts.append(Format.percent(fraction)) }
    case .failed: return item.error?.message ?? String(localized: "Error")
    case .finished:
      if let author = item.author { parts.append(author) }
      if let duration = item.duration { parts.append(MediaFormat.duration(duration)) }
    }
    parts.append(MediaFormat.summary(item.options))
    if item.state == .finished, let bytes = item.totalBytes { parts.append(Format.bytes(bytes)) }
    return parts.joined(separator: " · ")
  }
}

extension String {
  /// A number stays on the same line as its unit, and a dash on that of the words before it.
  var keepingUnits: String {
    replacing(/(\d) (?=\p{L}|%)/) { "\($0.output.1)\u{A0}" }.replacing(" –", with: "\u{A0}–")
  }
}

extension MediaInfo {
  /// Several links as one, so a single choice can apply to all of them.
  init(combining all: [MediaInfo]) {
    guard all.count > 1 else {
      self = all[0]
      return
    }
    self.init(title: "")
    hasVideo = all.contains(where: \.hasVideo)
    let videos = all.filter(\.hasVideo)
    let heights = Set(videos.flatMap { $0.choices.map(\.height) }).sorted(by: >)
    qualities = heights.map { height in
      // Each link downloads its best version up to this size.
      let bytes = videos.map { info in info.entries.isEmpty ? info.qualities.first { $0.height <= height }?.bytes : nil }
      return Quality(height: height, bytes: bytes.contains { $0 == nil } ? nil : bytes.reduce(0) { $0 + ($1 ?? 0) })
    }
    compatibleHeight = videos.allSatisfy { $0.isCompatible(maxHeight: nil) } ? .max : videos.compactMap(\.compatibleHeight).min()
  }

  /// "Someone · 12 items · 10:35".
  var detail: String {
    var parts: [String] = []
    if let author { parts.append(author) }
    if !entries.isEmpty { parts.append(String(localized: "\(entries.count) items")) }
    if let duration { parts.append(MediaFormat.duration(duration)) }
    return parts.joined(separator: " · ")
  }

  /// Qualities to choose from. A playlist's videos differ, so it gets the usual sizes.
  var choices: [Quality] {
    entries.isEmpty ? qualities : [2160, 1440, 1080, 720, 480, 360].map { Quality(height: $0) }
  }
}

extension MediaInfo.Quality {
  /// "2160p 4K", "1080p60" or "720p".
  var title: String {
    var name = "\(height)p"
    if let fps, fps > 30 { name += "\(fps)" }
    if height == 4320 { name += " 8K" } else if height == 2160 { name += " 4K" }
    return name
  }
}

extension VideoFormat {
  var title: String {
    switch self {
    case .mp4: "MP4"
    case .mov: "MOV"
    case .mkv: "MKV"
    case .webm: "WebM"
    case .avi: "AVI"
    case .flv: "FLV"
    case .original: String(localized: "Original")
    }
  }
}

extension AudioFormat {
  var title: String {
    switch self {
    case .mp3: "MP3"
    case .m4a: "M4A"
    case .wav: "WAV"
    case .flac: "FLAC"
    case .alac: "ALAC"
    case .aac: "AAC"
    case .opus: "Opus"
    case .vorbis: "OGG"
    case .original: String(localized: "Original")
    }
  }
}

enum MediaFormat {
  static func duration(_ seconds: Double) -> String {
    Duration.seconds(Int(seconds)).formatted(.time(pattern: seconds >= 3600 ? .hourMinuteSecond : .minuteSecond))
  }

  /// "MP4 · 1080p" or "MP3 · 320 kbps".
  static func summary(_ options: MediaOptions) -> String {
    switch options.kind {
    case .video:
      return [options.videoFormat.title, options.maxHeight.map { "\($0)p" }].compactMap(\.self).joined(separator: " · ")
    case .audio:
      let rate = options.audioFormat.hasBitrate ? options.audioBitrate : nil
      return [options.audioFormat.title, rate.map { String(localized: "\($0) kbps") }].compactMap(\.self).joined(separator: " · ")
    }
  }
}
