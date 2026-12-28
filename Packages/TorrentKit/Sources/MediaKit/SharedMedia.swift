import Foundation

/// Audio and video files that other apps handed to Swirl. Each is kept in a folder of its own until it has been saved where the person wants it, and
/// goes by a link of its own kind, so that everything that can be done with a link from the web can be done with it.
public struct SharedMedia: Sendable {
  private static let scheme = "swirl-shared://"
  public let folder: URL

  public init(folder: URL) { self.folder = folder }

  public static func isShared(_ link: String) -> Bool { link.hasPrefix(scheme) }

  /// Whether a file is audio or video, going by its name: many apps don't say what they share.
  public static func isMedia(_ name: String) -> Bool { type(of: name) != nil }

  /// What a site would call it. The downloader goes by that.
  public static func type(of name: String) -> String? {
    let end = (name as NSString).pathExtension.lowercased()
    return films.contains(end) ? "video/" + end : songs.contains(end) ? "audio/" + end : nil
  }

  private static let films: Set<String> = ["mp4", "m4v", "mov", "mkv", "webm", "avi", "flv", "wmv", "mpg", "mpeg", "ts", "m2ts", "3gp", "ogv"]
  private static let songs: Set<String> = [
    "mp3", "m4a", "aac", "flac", "wav", "aiff", "aif", "alac", "opus", "ogg", "oga", "wma", "amr", "mka", "weba", "caf",
  ]

  /// Whether a file begins like audio or video. A name can say anything, and it's better to find out before a format is chosen.
  public static func beginsLikeMedia(_ file: URL) -> Bool {
    guard let handle = try? FileHandle(forReadingFrom: file) else { return false }
    defer { try? handle.close() }
    let start = [UInt8]((try? handle.read(upToCount: 400)) ?? Data())
    func has(_ text: String, at place: Int = 0) -> Bool { start.count >= place + text.utf8.count && Array(start[place..<place + text.utf8.count]) == Array(text.utf8) }
    func begins(_ bytes: UInt8...) -> Bool { start.starts(with: bytes) }
    return ["ftyp", "moov", "mdat", "wide", "free", "skip"].contains { has($0, at: 4) }  // MP4 and MOV
      || begins(0x1A, 0x45, 0xDF, 0xA3)  // Matroska and WebM
      || has("RIFF") || has("FORM") || has("FLV") || has("OggS") || has("fLaC") || has("caff") || has("#!AMR") || has("ID3")
      || begins(0x30, 0x26, 0xB2, 0x75)  // Windows Media
      || begins(0, 0, 1, 0xBA) || begins(0, 0, 1, 0xB3)  // MPEG
      || start.count > 188 && start[0] == 0x47 && start[188] == 0x47 || start.count > 196 && start[4] == 0x47 && start[196] == 0x47  // Transport streams
      || start.count > 1 && start[0] == 0xFF && start[1] & 0xE0 == 0xE0  // MP3 and AAC without anything before them
  }

  /// The links in what one part of the app hands to another, one in each line.
  public static func links(in text: String) -> [String] { text.split(whereSeparator: \.isNewline).map(String.init).filter(isShared) }

  /// The file's own name, for people to read.
  public static func name(of link: String) -> String? {
    guard isShared(link) else { return nil }
    return link.dropFirst(scheme.count).split(separator: "/", maxSplits: 1).last.flatMap { String($0).removingPercentEncoding }
  }

  /// Keeps a copy of a file and returns its link.
  /// - Parameter moving: Takes the file itself, if it's one that was made for this.
  public func take(_ file: URL, named name: String? = nil, moving: Bool = false) throws -> String {
    // Without anything that has a meaning in a path, and short enough for every system.
    var name = (name ?? file.lastPathComponent).components(separatedBy: CharacterSet(charactersIn: "/\\:\0").union(.newlines)).joined(separator: " ")
      .trimmingCharacters(in: .whitespaces)
    if name.isEmpty || name.allSatisfy({ $0 == "." }) { name = "Media" }
    let (base, end) = ((name as NSString).deletingPathExtension, (name as NSString).pathExtension)
    if name.utf8.count > 200 { name = String(base.prefix(60)) + (end.isEmpty ? "" : "." + end.prefix(12)) }
    let id = UUID().uuidString, own = folder.appending(path: id, directoryHint: .isDirectory)
    try FileManager.default.createDirectory(at: own, withIntermediateDirectories: true)
    let copy = own.appending(path: name)
    do {
      if moving { try FileManager.default.moveItem(at: file, to: copy) } else { try FileManager.default.copyItem(at: file, to: copy) }
    } catch {
      try? FileManager.default.removeItem(at: own)
      throw error
    }
    return Self.scheme + id + "/" + (name.addingPercentEncoding(withAllowedCharacters: .alphanumerics) ?? "Media")
  }

  /// The copy, if it's still there. A link from elsewhere can't lead to any other file.
  public func file(for link: String) -> URL? {
    guard let own = place(of: link), let name = Self.name(of: link), !name.contains("/"), name != "..", name != "." else { return nil }
    let file = own.appending(path: name)
    return FileManager.default.fileExists(atPath: file.path) ? file : nil
  }

  /// Lets go of the copy, once it was saved elsewhere or isn't wanted any more.
  public func discard(_ link: String) { if let own = place(of: link) { try? FileManager.default.removeItem(at: own) } }

  /// What nobody chose anything for before the app was closed.
  public func discardAll(except links: some Sequence<String>) {
    let kept = Set(links.compactMap { place(of: $0)?.lastPathComponent })
    for own in (try? FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: nil)) ?? [] where !kept.contains(own.lastPathComponent) {
      try? FileManager.default.removeItem(at: own)
    }
  }

  private func place(of link: String) -> URL? {
    guard Self.isShared(link), let id = link.dropFirst(Self.scheme.count).split(separator: "/").first, let id = UUID(uuidString: String(id)) else { return nil }
    return folder.appending(path: id.uuidString, directoryHint: .isDirectory)
  }
}
