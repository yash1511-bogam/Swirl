import Foundation

/// What a file is, going by its first bytes, its name or its media type.
public enum ContentKind: String, Sendable, Codable, CaseIterable {
  case webPage, program, archive, diskImage, document, image, video, audio, torrent, text

  /// In a sentence: "It looks like a web page."
  public var label: String {
    switch self {
    case .webPage: String(localized: "a web page")
    case .program: String(localized: "a program")
    case .archive: String(localized: "an archive")
    case .diskImage: String(localized: "a disk image")
    case .document: String(localized: "a document")
    case .image: String(localized: "a picture")
    case .video: String(localized: "a video")
    case .audio: String(localized: "a sound file")
    case .torrent: String(localized: "a torrent file")
    case .text: String(localized: "text")
    }
  }

  /// As a heading, when files linked on a page are chosen by kind.
  public var title: String {
    switch self {
    case .webPage: String(localized: "Web Pages")
    case .program: String(localized: "Programs")
    case .archive: String(localized: "Archives")
    case .diskImage: String(localized: "Disk Images")
    case .document: String(localized: "Documents")
    case .image: String(localized: "Pictures")
    case .video: String(localized: "Videos")
    case .audio: String(localized: "Audio")
    case .torrent: String(localized: "Torrents")
    case .text: String(localized: "Text")
    }
  }
}

/// Compares what a file's name promises with what its first bytes are, to warn about an error page saved as "setup.dmg" or
/// a program disguised as "invoice.pdf".
enum ContentSniffer {
  /// How much of the start is looked at.
  static let window = 4_096

  /// What the start of a file shows it is, where that's clear.
  static func kind(of start: Data) -> ContentKind? {
    let bytes = [UInt8](start.prefix(window))
    guard !bytes.isEmpty else { return nil }
    func has(_ text: String, at place: Int = 0) -> Bool {
      let pattern = Array(text.utf8)
      return bytes.count >= place + pattern.count && Array(bytes[place..<place + pattern.count]) == pattern
    }
    func begins(_ magic: UInt8...) -> Bool { bytes.starts(with: magic) }

    if has("ID3") || has("fLaC") || has("OggS") || has("#!AMR") || has("caff") || has("RIFF") && has("WAVE", at: 8)
      || has("FORM") && has("AIFF", at: 8)
    {
      return .audio
    }
    if begins(0xCF, 0xFA, 0xED, 0xFE) || begins(0xCE, 0xFA, 0xED, 0xFE) || begins(0xFE, 0xED, 0xFA, 0xCF) || begins(0xFE, 0xED, 0xFA, 0xCE)
      || begins(0xCA, 0xFE, 0xBA, 0xBE) || begins(0x7F, 0x45, 0x4C, 0x46) || has("MZ") || has("#!")
    {
      return .program
    }
    if has("%PDF-") { return .document }
    if begins(0x50, 0x4B, 0x03, 0x04) || begins(0x50, 0x4B, 0x05, 0x06) || begins(0x50, 0x4B, 0x07, 0x08) || begins(0x1F, 0x8B) || has("BZh")
      || begins(0xFD, 0x37, 0x7A, 0x58, 0x5A, 0x00) || begins(0x37, 0x7A, 0xBC, 0xAF, 0x27, 0x1C) || has("Rar!\u{1A}\u{07}")
      || begins(0x28, 0xB5, 0x2F, 0xFD) || has("ustar", at: 257) || has("xar!") || has("!<arch>") || begins(0xED, 0xAB, 0xEE, 0xDB) || has("MSCF")
    {
      return .archive
    }
    if has("encrcdsa") || has("cdsaencr") { return .diskImage }
    if begins(0x89, 0x50, 0x4E, 0x47) || begins(0xFF, 0xD8, 0xFF) || has("GIF87a") || has("GIF89a") || has("RIFF") && has("WEBP", at: 8)
      || has("II*\u{0}") || has("MM\u{0}*")
    {
      return .image
    }
    if has("ftyp", at: 4) {
      let brand = bytes.count >= 12 ? String(decoding: bytes[8..<12], as: UTF8.self) : ""
      if ["heic", "heix", "mif1", "msf1", "avif"].contains(brand) { return .image }
      if ["M4A ", "M4B ", "M4P "].contains(brand) { return .audio }
      return .video
    }
    if begins(0x1A, 0x45, 0xDF, 0xA3) || has("RIFF") && has("AVI ", at: 8) || has("FLV") || begins(0x00, 0x00, 0x01, 0xBA)
      || begins(0x00, 0x00, 0x01, 0xB3) || begins(0x30, 0x26, 0xB2, 0x75) || bytes.count > 188 && bytes[0] == 0x47 && bytes[188] == 0x47
    {
      return .video
    }
    if isTorrent(bytes) { return .torrent }
    if isWebPage(bytes) { return .webPage }
    return looksLikeText(bytes) ? .text : nil
  }

  /// A bencoded dictionary that begins with one of a torrent file's keys.
  static func isTorrent(_ bytes: [UInt8]) -> Bool {
    guard bytes.first == UInt8(ascii: "d") else { return false }
    let keys = ["8:announce", "13:announce-list", "4:info", "7:comment", "10:created by", "13:creation date", "8:encoding", "8:url-list", "5:nodes"]
    return keys.contains { key in
      let pattern = Array(key.utf8)
      return bytes.count > pattern.count && Array(bytes[1...pattern.count]) == pattern
    }
  }

  /// How browsers recognise HTML (the WHATWG's sniffing standard): one of a few tags, after spaces.
  static func isWebPage(_ bytes: [UInt8]) -> Bool {
    var start = 0
    if bytes.starts(with: [0xEF, 0xBB, 0xBF]) { start = 3 }
    while start < bytes.count, [0x09, 0x0A, 0x0C, 0x0D, 0x20].contains(bytes[start]) { start += 1 }
    let head = String(decoding: bytes[start..<min(bytes.count, start + 32)], as: UTF8.self).lowercased()
    let tags = ["<!doctype html", "<html", "<head", "<script", "<iframe", "<h1", "<div", "<font", "<table", "<a", "<style", "<title", "<b", "<body", "<br", "<p", "<!--"]
    return tags.contains { tag in
      guard head.hasPrefix(tag) else { return false }
      // The tag has to end there: "<b" is bold, "<base" isn't on the list.
      let next = head.dropFirst(tag.count).first
      return tag == "<!--" || tag == "<!doctype html" || next == nil || next == " " || next == ">" || next == "\t" || next == "\n"
    }
  }

  /// Text has no zero bytes, hardly any control characters, and reads as UTF-8.
  static func looksLikeText(_ bytes: [UInt8]) -> Bool {
    guard !bytes.isEmpty, !bytes.contains(0) else { return false }
    let controls = bytes.filter { $0 < 0x20 && ![0x09, 0x0A, 0x0C, 0x0D, 0x1B].contains($0) }.count
    guard controls * 100 <= bytes.count else { return false }
    // A character can be cut off at the end of what was read.
    for cut in 0...min(3, bytes.count - 1) where String(bytes: bytes.dropLast(cut), encoding: .utf8) != nil { return true }
    return false
  }

  /// What a name's ending promises, the likeliest first. Nil for endings that say nothing about what's inside.
  static func kinds(forEnding ending: String) -> [ContentKind]? {
    switch ending {
    case "zip", "gz", "tgz", "tar", "bz2", "tbz", "tbz2", "xz", "txz", "7z", "rar", "zst", "lz4", "cab", "xpi", "whl", "nupkg", "crx", "pkg",
      "mpkg", "deb", "rpm":
      [.archive]
    case "jar", "apk", "aab", "ipa", "appx", "msix", "xapk": [.program, .archive]
    case "docx", "xlsx", "pptx", "odt", "ods", "odp", "epub", "pages", "numbers", "key": [.document, .archive]
    case "dmg", "iso", "img", "vhd", "vmdk", "qcow2": [.diskImage, .archive]
    case "exe", "dll", "scr", "appimage", "run", "elf": [.program]
    case "sh", "command", "bash", "zsh", "ps1", "bat", "cmd": [.program, .text]
    case "pdf": [.document]
    case "txt", "md", "csv", "tsv", "json", "xml", "log", "srt", "vtt", "ini", "yaml", "yml", "nfo", "rtf", "cue", "sfv", "sha256", "sha512", "md5":
      [.text]
    case "svg": [.image, .text]
    case "jpg", "jpeg", "png", "gif", "webp", "heic", "heif", "avif", "tif", "tiff": [.image]
    case "mp4", "m4v", "mov", "mkv", "webm", "avi", "flv", "m2ts", "mpg", "mpeg", "wmv", "3gp", "ogv": [.video, .audio]
    case "ts": [.video, .audio, .text]
    case "mp3", "m4a", "m4b", "aac", "flac", "wav", "ogg", "oga", "opus", "aif", "aiff", "caf", "wma", "amr": [.audio, .video]
    case "torrent": [.torrent]
    case "html", "htm", "xhtml", "shtml": [.webPage, .text]
    default: nil
    }
  }

  /// The kind a name's ending stands for. Old Office files and installers can't be told by their start, but have a kind.
  static func kind(ofEnding ending: String) -> ContentKind? {
    if let kinds = kinds(forEnding: ending) { return kinds.first }
    switch ending {
    case "doc", "xls", "ppt": return .document
    case "msi": return .program
    default: return nil
    }
  }

  /// The kind a media type stands for.
  static func kind(ofType type: String) -> ContentKind? {
    let type = type.lowercased()
    switch type {
    case "text/html", "application/xhtml+xml": return .webPage
    case "application/x-bittorrent": return .torrent
    case "application/pdf", "application/msword", "application/epub+zip": return .document
    case "application/x-apple-diskimage", "application/x-iso9660-image": return .diskImage
    case "application/x-msdownload", "application/vnd.microsoft.portable-executable", "application/x-msi", "application/vnd.android.package-archive",
      "application/x-executable", "application/x-mach-binary":
      return .program
    case "application/zip", "application/x-zip-compressed", "application/gzip", "application/x-gzip", "application/x-tar", "application/x-bzip2",
      "application/x-xz", "application/x-7z-compressed", "application/vnd.rar", "application/x-rar-compressed", "application/zstd",
      "application/x-debian-package", "application/vnd.debian.binary-package", "application/x-rpm":
      return .archive
    default:
      if type.hasPrefix("video/") { return .video }
      if type.hasPrefix("audio/") { return .audio }
      if type.hasPrefix("image/") { return .image }
      if type.hasPrefix("text/") { return .text }
      if type.hasPrefix("application/vnd.openxmlformats-officedocument") || type.hasPrefix("application/vnd.oasis.opendocument") { return .document }
      return nil
    }
  }

  /// The kind the content shows, if the name promises something else.
  static func mismatch(name: String, start: Data) -> ContentKind? {
    guard let promised = kinds(forEnding: DownloadNames.ending(of: name)), let found = kind(of: start), !promised.contains(found) else { return nil }
    return found
  }
}
