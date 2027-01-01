import Foundation

/// Files that are left out when a transfer is added, such as samples or files with some endings. Nothing is left out
/// unless the person asked for it, and never everything a torrent brings.
public struct FileSkipRules: Sendable, Codable, Hashable {
  /// Short previews that come along with films, in a folder or with a name that says "sample".
  public var skipsSamples = false
  /// Endings without their dot, such as "nfo" or "exe".
  public var endings: [String] = []
  /// Words in a file's name.
  public var words: [String] = []

  public init(skipsSamples: Bool = false, endings: [String] = [], words: [String] = []) {
    self.skipsSamples = skipsSamples
    self.endings = endings
    self.words = words
  }

  public init(from decoder: any Decoder) throws {
    let c = try decoder.container(keyedBy: CodingKeys.self)
    skipsSamples = try c.decodeIfPresent(Bool.self, forKey: .skipsSamples) ?? false
    endings = Array((try c.decodeIfPresent([String].self, forKey: .endings) ?? []).prefix(Self.maximumEntries))
    words = Array((try c.decodeIfPresent([String].self, forKey: .words) ?? []).prefix(Self.maximumEntries))
  }

  private enum CodingKeys: String, CodingKey { case skipsSamples, endings, words }

  static let maximumEntries = 100

  public var isEmpty: Bool { !skipsSamples && endings.isEmpty && words.isEmpty }

  /// A file of a torrent, for deciding.
  public struct File: Sendable, Hashable {
    public var index: Int
    public var path: [String]
    public var size: Int64
    public init(index: Int, path: [String], size: Int64) {
      self.index = index
      self.path = path
      self.size = size
    }
  }

  /// The indexes of the files to leave out. Empty if that would be everything there is to download.
  public func skipped(_ files: [File]) -> Set<Int> {
    guard !isEmpty, !files.isEmpty else { return [] }
    let total = files.reduce(Int64(0)) { $0 + max($1.size, 0) }
    let endings = Set(self.endings.map { $0.trimmingCharacters(in: CharacterSet(charactersIn: ". ")).lowercased() }.filter { !$0.isEmpty })
    let words = self.words.map { TextMatch.folded($0.trimmingCharacters(in: .whitespaces)) }.filter { !$0.isEmpty }
    var skipped = Set<Int>()
    for file in files {
      let name = file.path.last ?? ""
      let ending = (name as NSString).pathExtension.lowercased()
      if !ending.isEmpty, endings.contains(ending) {
        skipped.insert(file.index)
      } else if !words.isEmpty, case let folded = TextMatch.folded(name), words.contains(where: { folded.contains($0) }) {
        skipped.insert(file.index)
      } else if skipsSamples, Self.isSample(file, of: total) {
        skipped.insert(file.index)
      }
    }
    // A torrent that's nothing but a sample is wanted as it is.
    let left = files.filter { !skipped.contains($0.index) && $0.size > 0 }
    return left.isEmpty ? [] : skipped
  }

  /// A file whose name or folder says "sample", and that's small next to the rest. A film called "The Sample" is
  /// most of its torrent, so it stays.
  static func isSample(_ file: File, of total: Int64) -> Bool {
    guard file.path.contains(where: Self.saysSample) else { return false }
    return total > 0 && file.size * 10 < total
  }

  /// "Sample", "sample.mkv", "film-sample.mkv", "Samples", but not "Sampler".
  static func saysSample(_ component: String) -> Bool {
    let folded = Array(TextMatch.folded(component).unicodeScalars)
    let word = Array("sample".unicodeScalars)
    guard folded.count >= word.count else { return false }
    func isLetter(_ scalar: Unicode.Scalar) -> Bool { CharacterSet.letters.contains(scalar) }
    for start in 0...(folded.count - word.count) where Array(folded[start..<start + word.count]) == word {
      if start > 0, isLetter(folded[start - 1]) { continue }
      var end = start + word.count
      if end < folded.count, folded[end] == "s" { end += 1 }
      if end < folded.count, isLetter(folded[end]) { continue }
      return true
    }
    return false
  }
}
