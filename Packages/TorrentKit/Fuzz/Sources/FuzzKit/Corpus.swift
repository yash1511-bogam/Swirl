#if canImport(CryptoKit)
import CryptoKit
#endif
import Foundation

/// Inputs on disk: corpus folders, single files, and what's written back.
enum CorpusFiles {
  /// Every file in these folders and below, except hidden ones, in a stable order.
  static func files(in directory: URL) -> [URL] {
    guard
      let walker = FileManager.default.enumerator(
        at: directory, includingPropertiesForKeys: [.isRegularFileKey], options: [.skipsHiddenFiles])
    else { return [] }
    var found: [URL] = []
    for case let url as URL in walker where (try? url.resourceValues(forKeys: [.isRegularFileKey]))?.isRegularFile == true {
      found.append(url)
    }
    return found.sorted { $0.path < $1.path }
  }

  static func isDirectory(_ path: String) -> Bool {
    var isDirectory: ObjCBool = false
    return FileManager.default.fileExists(atPath: path, isDirectory: &isDirectory) && isDirectory.boolValue
  }

  /// The name libFuzzer gives an input: its SHA-1 in hexadecimal.
  static func name(_ bytes: [UInt8]) -> String {
    #if canImport(CryptoKit)
    return Insecure.SHA1.hash(data: bytes).map { String(format: "%02x", $0) }.joined()
    #else
    var hash: UInt64 = 0xCBF2_9CE4_8422_2325
    for byte in bytes { hash = (hash ^ UInt64(byte)) &* 0x0000_0100_0000_01B3 }
    return String(hash, radix: 16) + "-\(bytes.count)"
    #endif
  }

  @discardableResult
  static func write(_ bytes: [UInt8], into directory: URL) -> URL? {
    try? FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    let url = directory.appending(path: name(bytes))
    guard !FileManager.default.fileExists(atPath: url.path) else { return url }
    return (try? Data(bytes).write(to: url)) == nil ? nil : url
  }
}

/// The inputs a run works with, each once.
struct Corpus {
  private(set) var inputs: [[UInt8]] = []
  private var known = Set<[UInt8]>()

  var count: Int { inputs.count }

  @discardableResult
  mutating func add(_ input: [UInt8]) -> Bool {
    guard known.insert(input).inserted else { return false }
    inputs.append(input)
    return true
  }

  /// One to change next. Newer ones are picked more often: they're where new coverage was found last.
  func pick(_ random: inout FuzzRandom) -> [UInt8] {
    if inputs.count > 16, random.chance(3) { return inputs[inputs.count - 1 - random.below(16)] }
    return inputs[random.below(inputs.count)]
  }
}
