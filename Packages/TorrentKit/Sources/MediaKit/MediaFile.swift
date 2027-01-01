#if canImport(AVFoundation)
import AVFoundation

/// What the system knows about a file on this device.
public enum MediaFile {
  /// Nil for a file it can't read, which doesn't have to mean that nobody can.
  public static func info(of file: URL) async -> MediaInfo? {
    // The system would load an address from the web itself, without the route.
    guard file.isFileURL else { return nil }
    let asset = AVURLAsset(url: file)
    guard let tracks = try? await asset.load(.tracks) else { return nil }
    let pictures = tracks.filter { $0.mediaType == .video }
    guard !pictures.isEmpty || tracks.contains(where: { $0.mediaType == .audio }) else { return nil }
    var info = MediaInfo(title: file.deletingPathExtension().lastPathComponent)
    if let duration = try? await asset.load(.duration).seconds, duration.isFinite, duration > 0 { info.duration = duration }
    info.thumbnail = file.absoluteString
    info.hasVideo = !pictures.isEmpty
    for item in (try? await asset.load(.commonMetadata)) ?? [] where item.commonKey == .commonKeyArtist { info.author = try? await item.load(.stringValue) }
    guard let picture = pictures.first, let (size, rate, formats) = try? await picture.load(.naturalSize, .nominalFrameRate, .formatDescriptions) else { return info }
    // Films from a phone are often upright. They're called by their shorter side, like others.
    let height = Int(min(abs(size.width), abs(size.height), 100_000).rounded())
    if height >= 100 {
      let bytes = (try? file.resourceValues(forKeys: [.fileSizeKey]))?.fileSize.map(Int64.init)
      info.qualities = [.init(height: height, fps: rate >= 1 && rate < 10_000 ? Int(rate.rounded()) : nil, bytes: bytes)]
    }
    if formats.contains(where: { $0.mediaSubType == .h264 }) { info.compatibleHeight = height }
    return info
  }
}
#endif
