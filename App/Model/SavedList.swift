import Foundation

/// Reads lists that the app saved. If something in one can't be read, the rest still can, and the file is put aside before
/// the app writes a new one over it.
enum SavedList {
  @MainActor static var onFailure: ((any Error) -> Void)?
  @MainActor private static var failing: Set<URL> = []

  static func load<Element: Decodable>(_ type: [Element].Type, from url: URL) -> [Element]? {
    guard let data = try? Data(contentsOf: url) else { return nil }
    guard let all = try? JSONDecoder().decode([Lenient<Element>].self, from: data) else {
      setAside(url)
      return nil
    }
    let good = all.compactMap(\.value)
    if good.count < all.count { setAside(url) }
    return good
  }

  static func setAside(_ url: URL) {
    let copy = url.deletingPathExtension().appendingPathExtension("damaged").appendingPathExtension(url.pathExtension)
    try? FileManager.default.removeItem(at: copy)
    try? FileManager.default.copyItem(at: url, to: copy)
  }

  @MainActor
  static func save<Value: Encodable>(_ value: Value?, to url: URL) {
    do {
      if let value {
        let data = try JSONEncoder().encode(value)
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try data.write(to: url, options: .atomic)
      } else if FileManager.default.fileExists(atPath: url.path) {
        try FileManager.default.removeItem(at: url)
      }
      failing.remove(url)
    } catch {
      if failing.insert(url).inserted { onFailure?(error) }
    }
  }

  /// Nil instead of an error, so that one part doesn't take the others with it.
  struct Lenient<Value: Decodable>: Decodable {
    var value: Value?
    init(from decoder: any Decoder) throws { value = try? Value(from: decoder) }
  }
}
