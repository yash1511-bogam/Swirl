import Foundation

/// Lists of checksums that are published next to files: `SHA256SUMS`, `file.iso.sha256` and the like, in the forms GNU's and
/// BSD's tools write, also inside a PGP signature. They come from the same server as the file, so they find damage on the
/// way, but can't prove who made the file.
public enum ChecksumFile {
  public struct Entry: Sendable, Hashable {
    /// The file it's for, as written. Nil in a file that holds one checksum and nothing else.
    public var name: String?
    public var digest: DownloadDigest
  }

  public static let limit = 1 << 20
  static let lineLimit = 100_000

  /// Reads one. `hint` is the kind its own name says, such as SHA-512 for `SHA512SUMS`.
  public static func read(_ data: Data, hint: DownloadDigest.Algorithm? = nil) -> [Entry] {
    guard data.count <= limit, !data.contains(0) else { return [] }
    let text = String(decoding: data, as: UTF8.self)
    var entries: [Entry] = []
    var inHeader = false, inSignature = false
    // Gentoo's lists name each kind in a comment above its lines. Lines under a kind that isn't known are passed over.
    var section = hint
    var skipsSection = false
    for raw in text.split(omittingEmptySubsequences: true, whereSeparator: \.isNewline).prefix(lineLimit) {
      guard raw.utf8.count <= 4_096 else { continue }
      var line = raw.trimmingCharacters(in: .whitespaces)
      switch line {
      case "-----BEGIN PGP SIGNED MESSAGE-----":
        inHeader = true
        continue
      case "-----BEGIN PGP SIGNATURE-----":
        inSignature = true
        continue
      case "-----END PGP SIGNATURE-----":
        inSignature = false
        continue
      default:
        break
      }
      if inSignature || line.isEmpty { continue }
      if inHeader {
        if line.contains(":"), !line.contains(" (") { continue }
        inHeader = false
      }
      // Signed text puts "- " before lines that begin with a dash.
      if line.hasPrefix("- ") { line = String(line.dropFirst(2)) }
      if line.hasPrefix("#") {
        let words = line.dropFirst().split(separator: " ")
        if words.count == 2, words[1].uppercased() == "HASH" {
          section = DownloadDigest.Algorithm(name: String(words[0]))
          skipsSection = section == nil
        }
        continue
      }
      guard !skipsSection else { continue }
      if let entry = tagged(line) ?? plain(line, section) {
        entries.append(entry)
        if entries.count >= lineLimit { break }
      }
    }
    return entries
  }

  /// `SHA256 (name) = hex`, as BSD's and OpenSSL's tools write it.
  static func tagged(_ line: String) -> Entry? {
    guard let open = line.firstIndex(of: "("), let close = line.lastIndex(of: ")"), open < close else { return nil }
    guard let algorithm = DownloadDigest.Algorithm(name: line[..<open].trimmingCharacters(in: .whitespaces)) else { return nil }
    let rest = line[line.index(after: close)...].trimmingCharacters(in: .whitespaces)
    guard rest.hasPrefix("=") else { return nil }
    guard let digest = DownloadDigest(text: rest.dropFirst().trimmingCharacters(in: .whitespaces), as: algorithm, from: .checksumFile) else { return nil }
    let name = String(line[line.index(after: open)..<close])
    return Entry(name: name.isEmpty ? nil : name, digest: digest)
  }

  /// `hex  name` or `hex *name`, as GNU's tools write it. A backslash in front means the name has escaped characters.
  static func plain(_ line: String, _ hint: DownloadDigest.Algorithm?) -> Entry? {
    var rest = Substring(line)
    let isEscaped = rest.hasPrefix("\\")
    if isEscaped { rest = rest.dropFirst() }
    let end = rest.firstIndex(where: { $0 == " " || $0 == "\t" }) ?? rest.endIndex
    let value = String(rest[..<end])
    guard value.count >= 32, value.allSatisfy(\.isHexDigit) else { return nil }
    guard let digest = hint.flatMap({ DownloadDigest(text: value, as: $0, from: .checksumFile) }) ?? DownloadDigest(text: value, from: .checksumFile)
    else { return nil }
    var name = rest[end...].drop(while: { $0 == " " || $0 == "\t" })
    // A star says it was read as binary, which makes no difference.
    if name.hasPrefix("*") { name = name.dropFirst() }
    var text = String(name)
    if isEscaped { text = text.replacingOccurrences(of: "\\n", with: "\n").replacingOccurrences(of: "\\\\", with: "\\") }
    return Entry(name: text.isEmpty ? nil : text, digest: digest)
  }

  /// The checksum in one for a file called `name`. A file named after the downloaded one may hold just its checksum.
  public static func digest(for name: String, in data: Data, hint: DownloadDigest.Algorithm? = nil, namedAfterFile: Bool = false) -> DownloadDigest? {
    let entries = read(data, hint: hint)
    if let exact = entries.first(where: { $0.name.map(lastPart) == name }) { return exact.digest }
    let lower = name.lowercased()
    if let loose = entries.first(where: { $0.name.map(lastPart)?.lowercased() == lower }) { return loose.digest }
    if entries.count == 1, entries[0].name == nil || namedAfterFile { return entries[0].digest }
    return nil
  }

  private static func lastPart(_ path: String) -> String {
    path.split(whereSeparator: { $0 == "/" || $0 == "\\" }).last.map(String.init) ?? path
  }

  /// Where to look next to a file, the likeliest first, with the kind each name says.
  static func candidates(for url: URL) -> [(url: URL, hint: DownloadDigest.Algorithm?, namedAfterFile: Bool)] {
    guard var parts = URLComponents(url: url, resolvingAgainstBaseURL: true) else { return [] }
    parts.query = nil
    parts.fragment = nil
    guard let clean = parts.url else { return [] }
    let name = clean.lastPathComponent
    guard !name.isEmpty, name != "/", name.utf8.count <= 200 else { return [] }
    let folder = clean.deletingLastPathComponent()
    return [
      (folder.appending(path: name + ".sha256"), .sha256, true),
      (folder.appending(path: "SHA256SUMS"), .sha256, false),
      (folder.appending(path: name + ".sha512"), .sha512, true),
      (folder.appending(path: "SHA512SUMS"), .sha512, false),
      (folder.appending(path: "sha256sums.txt"), .sha256, false),
      (folder.appending(path: "checksums.txt"), nil, false),
    ]
  }
}
