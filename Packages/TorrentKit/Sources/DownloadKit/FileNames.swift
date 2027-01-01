import Foundation

/// Names for downloaded files that are safe on every system. What servers, links and Metalink files suggest comes from
/// strangers, so it's cleaned up before it's used.
public enum DownloadNames {
  /// The longest name most file systems take, in bytes.
  static let longest = 255

  /// A name made safe: no folders, no control, invisible or direction characters, nothing that some file system refuses, no
  /// dot at the start that would hide it, and not too long. Nil if nothing is left.
  public static func clean(_ suggested: String) -> String? {
    guard suggested.utf8.count <= 4_096, let last = suggested.split(whereSeparator: { $0 == "/" || $0 == "\\" }).last else { return nil }
    var scalars = String.UnicodeScalarView()
    for scalar in last.unicodeScalars {
      switch scalar.value {
      case 0..<0x20, 0x7F...0x9F: continue
      // These are invisible, or turn text around, which can make "exe.pdf" look like "fdp.exe". U+061C is Arabic's mark.
      case 0x061C, 0x200B...0x200F, 0x202A...0x202E, 0x2060...0x2069, 0xFEFF: continue
      // Others that show as nothing, such as a soft hyphen or a Hangul filler, and runs of spaces, could push a second ending
      // out of sight: "invoice.pdf", and far behind it ".exe". A run becomes one space.
      case _ where scalar.properties.isDefaultIgnorableCodePoint: continue
      case _ where scalar.properties.isWhitespace: if scalars.last != " " { scalars.append(" ") }
      // A slash can still be here: a mark that joins the character before it makes "/" and U+200D one character, which
      // isn't a slash for `split` above.
      default: scalars.append("<>:\"|?*/\\".unicodeScalars.contains(scalar) ? "_" : scalar)
      }
    }
    let ends = CharacterSet.whitespacesAndNewlines.union(CharacterSet(charactersIn: "."))
    var name = String(scalars).trimmingCharacters(in: ends)
    guard !name.isEmpty else { return nil }
    // Names that Windows and memory cards keep for devices.
    let stem = (name.split(separator: ".").first.map(String.init) ?? name).uppercased()
    if reservedNames.contains(stem) { name = "_" + name }
    // Cutting can end the name in a space or a dot again, or leave only its ending when one character is longer than the room.
    let short = shortened(name).trimmingCharacters(in: ends)
    return short.isEmpty ? nil : short
  }

  private static let reservedNames: Set<String> = Set(["CON", "PRN", "AUX", "NUL"] + (1...9).flatMap { ["COM\($0)", "LPT\($0)"] })

  /// A path inside a destination, like "Debian/netinst.iso": each part cleaned, nothing that leads out, and not too deep.
  public static func cleanPath(_ suggested: String) -> [String]? {
    let parts = suggested.split(whereSeparator: { $0 == "/" || $0 == "\\" }).map(String.init).filter { $0 != "." }
    guard !parts.isEmpty, parts.count <= 8, !parts.contains("..") else { return nil }
    let cleaned = parts.compactMap { clean($0) }
    return cleaned.count == parts.count ? cleaned : nil
  }

  /// Cuts a name to the longest a file system takes, keeping its ending.
  static func shortened(_ name: String, limit: Int = longest) -> String {
    guard name.utf8.count > limit else { return name }
    let (stem, ending) = split(name)
    var short = stem
    let room = max(limit - (ending.isEmpty ? 0 : ending.utf8.count + 1), 1)
    while short.utf8.count > room, !short.isEmpty { short.removeLast() }
    return ending.isEmpty ? short : short + "." + ending
  }

  /// A name's ending without its dot, in lower case: "zip" for "File.ZIP". Long or odd endings don't count.
  static func ending(of name: String) -> String {
    guard let dot = name.lastIndex(of: "."), dot != name.startIndex else { return "" }
    let ending = name[name.index(after: dot)...]
    guard !ending.isEmpty, ending.count <= 16, ending.allSatisfy({ $0.isASCII && ($0.isLetter || $0.isNumber) }) else { return "" }
    return ending.lowercased()
  }

  /// "Archive.tar.gz" is "Archive" and "tar.gz", so that a number goes before both endings.
  static func split(_ name: String) -> (stem: String, ending: String) {
    let ending = ending(of: name)
    guard !ending.isEmpty else { return (name, "") }
    var length = ending.count
    let rest = name.dropLast(length + 1)
    if ["gz", "bz2", "xz", "zst", "lz", "lzma"].contains(ending), rest.lowercased().hasSuffix(".tar"), rest.count > 4 { length += 4 }
    return (String(name.dropLast(length + 1)), String(name.suffix(length)))
  }

  /// The name with a number, for when it's taken: "File.zip", "File 2.zip", "File 3.zip", as Finder does it.
  static func numbered(_ name: String, _ number: Int) -> String {
    guard number > 1 else { return name }
    let (stem, ending) = split(name)
    let numbered = ending.isEmpty ? "\(stem) \(number)" : "\(stem) \(number).\(ending)"
    guard numbered.utf8.count > longest else { return numbered }
    // The number has to stay, so the stem gives way.
    let suffix = ending.isEmpty ? " \(number)" : " \(number).\(ending)"
    var short = stem
    while short.utf8.count + suffix.utf8.count > longest, !short.isEmpty { short.removeLast() }
    return short + suffix
  }

  /// The name for a download: the person's, else the server's suggestion, else the address's last part, with an ending that
  /// fits its type when it has none, or only one of a script that made it.
  static func choose(person: String?, server: String?, url: URL?, original: URL?, type: String?) -> String {
    if let person, let cleaned = clean(person) { return cleaned }
    let candidates = [server, url.flatMap(lastPart), original.flatMap(lastPart)]
    var name = candidates.lazy.compactMap { $0 }.compactMap { clean($0) }.first ?? String(localized: "Download")
    if let type, let wanted = ending(for: type) {
      let current = ending(of: name)
      if current.isEmpty || current == "bin" && wanted != "bin" {
        name = shortened(current.isEmpty ? name + "." + wanted : String(name.dropLast(current.count)) + wanted)
      } else if scriptEndings.contains(current), current != wanted {
        name = shortened(String(name.dropLast(current.count)) + wanted)
      }
    }
    return name
  }

  /// Endings of pages and scripts that hand out files, which say nothing about the file.
  static let scriptEndings: Set<String> = ["php", "asp", "aspx", "jsp", "cgi", "pl", "py", "do", "action", "html", "htm", "shtml", "xhtml"]

  /// The last part of an address. A script like `get.php?file=report.pdf` names the file in its query.
  static func lastPart(_ url: URL) -> String? {
    let part = url.lastPathComponent
    let isScript = part.isEmpty || part == "/" || scriptEndings.contains(ending(of: part)) || ending(of: part).isEmpty
    if isScript, let items = URLComponents(url: url, resolvingAgainstBaseURL: true)?.queryItems {
      for item in items.prefix(16) {
        guard let value = item.value, value.utf8.count <= 512 else { continue }
        let named = value.split(separator: "/").last.map(String.init) ?? value
        if ContentSniffer.kind(ofEnding: ending(of: named)) != nil { return named }
      }
    }
    return part.isEmpty || part == "/" ? nil : part
  }

  /// An ending for a media type, for names that have none.
  static func ending(for type: String) -> String? { endings[type.lowercased()] }

  private static let endings: [String: String] = [
    "application/zip": "zip", "application/x-zip-compressed": "zip", "application/gzip": "gz", "application/x-gzip": "gz",
    "application/x-tar": "tar", "application/x-bzip2": "bz2", "application/x-xz": "xz", "application/x-7z-compressed": "7z",
    "application/vnd.rar": "rar", "application/x-rar-compressed": "rar", "application/zstd": "zst", "application/pdf": "pdf",
    "application/x-apple-diskimage": "dmg", "application/x-iso9660-image": "iso", "application/vnd.android.package-archive": "apk",
    "application/x-msdownload": "exe", "application/vnd.microsoft.portable-executable": "exe", "application/x-msi": "msi",
    "application/x-debian-package": "deb", "application/vnd.debian.binary-package": "deb", "application/x-rpm": "rpm",
    "application/x-bittorrent": "torrent", "application/metalink4+xml": "meta4", "application/metalink+xml": "metalink",
    "application/json": "json", "application/xml": "xml", "text/xml": "xml", "text/plain": "txt", "text/csv": "csv", "text/html": "html",
    "application/epub+zip": "epub", "application/msword": "doc",
    "application/vnd.openxmlformats-officedocument.wordprocessingml.document": "docx",
    "application/vnd.openxmlformats-officedocument.spreadsheetml.sheet": "xlsx",
    "application/vnd.openxmlformats-officedocument.presentationml.presentation": "pptx", "image/jpeg": "jpg", "image/png": "png",
    "image/gif": "gif", "image/webp": "webp", "image/heic": "heic", "image/svg+xml": "svg", "image/tiff": "tiff", "video/mp4": "mp4",
    "video/webm": "webm", "video/x-matroska": "mkv", "video/quicktime": "mov", "video/x-msvideo": "avi", "video/mpeg": "mpg",
    "audio/mpeg": "mp3", "audio/mp4": "m4a", "audio/flac": "flac", "audio/ogg": "ogg", "audio/wav": "wav", "audio/x-wav": "wav",
    "audio/aac": "aac",
  ]

  /// A short name that's always the same for the same text (64-bit FNV-1a).
  static func stableHash(_ text: String) -> String {
    var hash: UInt64 = 0xcbf2_9ce4_8422_2325
    for byte in text.utf8 {
      hash ^= UInt64(byte)
      hash = hash &* 0x0000_0100_0000_01B3
    }
    return String(hash, radix: 16)
  }
}

/// Marks a downloaded file as coming from the internet, so that macOS checks a program in it before it first runs, and shows
/// where it came from. iOS and Android have no such mark: there, apps can't start programs from downloads.
enum Quarantine {
  static func mark(_ file: URL, from source: URL?, page: URL?) {
    #if os(macOS)
    // The keys of Launch Services' quarantine dictionary.
    var properties: [String: Any] = ["LSQuarantineAgentName": "Swirl", "LSQuarantineType": "LSQuarantineTypeWebDownload"]
    if let identifier = Bundle.main.bundleIdentifier { properties["LSQuarantineAgentBundleIdentifier"] = identifier }
    if let source { properties["LSQuarantineDataURL"] = source }
    if let page { properties["LSQuarantineOriginURL"] = page }
    var values = URLResourceValues()
    values.quarantineProperties = properties
    var file = file
    try? file.setResourceValues(values)
    #endif
  }
}
