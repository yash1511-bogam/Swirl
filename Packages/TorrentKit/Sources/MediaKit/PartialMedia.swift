import Foundation

/// Whether the start of a download can be played before the rest is there.
enum PartialMedia {
  /// - Parameter folder: Where one download arrives.
  /// - Returns: Its file and the name it will have, if picture and sound arrive together, and in an order that doesn't need the file's end.
  static func find(in folder: URL) -> (file: URL, name: String)? {
    let files = (try? FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: nil)) ?? []
    // Once all of it is there, it loses that ending, and what's made of it is called "temp" at first.
    let arriving = files.filter { $0.pathExtension == "part" }
    let parts = arriving.isEmpty ? files.filter { SharedMedia.isMedia($0.lastPathComponent) && !$0.lastPathComponent.contains(".temp.") } : arriving
    guard parts.count == 1, let part = parts.first else { return nil }
    let name = arriving.isEmpty ? part.lastPathComponent : part.deletingPathExtension().lastPathComponent
    // "Film.f137.mp4" is a picture whose sound comes afterwards, in a file of its own.
    guard !name.contains(/\.f[^.]+\.[^.]+$/), !files.contains(where: { $0.lastPathComponent.contains(/\.f[^.]+\.[^.]+$/) }), beginsToPlay(part, named: name) else { return nil }
    return (part, name)
  }

  static func beginsToPlay(_ file: URL, named name: String) -> Bool {
    switch (name as NSString).pathExtension.lowercased() {
    case "mp3", "aac", "wav": return SharedMedia.beginsLikeMedia(file)
    case "mp4", "m4v", "m4a", "mov": return hasIndexFirst(file)
    default: return false
    }
  }

  /// An MP4 says where everything is either at its start or at its end. Only the first kind can be played while it arrives.
  private static func hasIndexFirst(_ file: URL) -> Bool {
    guard let handle = try? FileHandle(forReadingFrom: file), let there = try? handle.seekToEnd() else { return false }
    defer { try? handle.close() }
    var place: UInt64 = 0
    for _ in 0..<32 {
      guard (try? handle.seek(toOffset: place)) != nil, let head = try? handle.read(upToCount: 16), head.count == 16 else { return false }
      let bytes = [UInt8](head), kind = String(decoding: bytes[4..<8], as: UTF8.self)
      var size = bytes[0..<4].reduce(UInt64(0)) { $0 << 8 | UInt64($1) }
      if size == 1 { size = bytes[8..<16].reduce(UInt64(0)) { $0 << 8 | UInt64($1) } }
      guard size >= 8, size < 1 << 40 else { return false }
      if kind == "moov" { return place + size <= there }
      if kind == "mdat" { return false }
      place += size
    }
    return false
  }
}
