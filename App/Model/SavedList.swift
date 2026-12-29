import Foundation

/// Reads lists that the app saved. If something in one can't be read, the rest still can, and the file is put aside before
/// the app writes a new one over it.
enum SavedList {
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

  /// Nil instead of an error, so that one part doesn't take the others with it.
  struct Lenient<Value: Decodable>: Decodable {
    var value: Value?
    init(from decoder: any Decoder) throws { value = try? Value(from: decoder) }
  }
}
