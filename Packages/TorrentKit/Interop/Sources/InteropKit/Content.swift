import Foundation
import TorrentCore

/// Files made for the tests from a fixed seed: the same bytes on every machine, and nothing that came from anyone else.
public struct Dataset: Sendable, Codable, Hashable {
  public var layout: FileLayout
  /// The size of the single file. Unused for `many`.
  public var size: Int64

  public init(layout: FileLayout, size: Int64) {
    self.layout = layout
    self.size = layout == .one ? size : 0
  }

  /// The dataset that suits a cell: at least two and a half pieces, so that the last piece is a short one.
  public static func suiting(_ cell: Cell) -> Dataset {
    switch cell.layout {
    case .one:
      let minimum: Int64 = cell.line == .clean ? 8 << 20 : 3 << 20
      return Dataset(layout: .one, size: max(minimum, Int64(cell.pieceLength) * 5 / 2) + 12_345)
    case .many:
      return Dataset(layout: .many, size: 0)
    }
  }

  /// The folder of this dataset in the content folder.
  public var folder: String { layout == .one ? "one-\(size)" : "many-\(Matrix.manyFileCount)" }
  /// The torrent's name: the file, or the folder that holds the files.
  public var payloadName: String { layout == .one ? "Interop \(size).bin" : "Interop many" }

  /// Every file, with its path inside the payload folder (empty for a single file) and its size.
  public var files: [(path: String, size: Int64)] {
    switch layout {
    case .one:
      return [("", size)]
    case .many:
      return (0..<Matrix.manyFileCount).map { index in
        // Mostly small files, some empty, some larger, and a few names that aren't plain ASCII.
        let size: Int64 = index % 500 == 7 ? 200 * 1024 + Int64(index) : index % 97 == 0 ? 0 : Int64((index * 7_919) % 6_000)
        let name = index % 1_000 == 3 ? "Grüße \(index).txt" : index % 1_000 == 4 ? "日本語 \(index).bin" : "file \(index).bin"
        return ("part \(index / 1_000)/group \(index / 100 % 10)/\(name)", size)
      }
    }
  }
}

/// The SHA-256 of every file of a dataset.
public struct Manifest: Sendable, Codable, Hashable {
  public struct Entry: Sendable, Codable, Hashable {
    public var path: String
    public var size: Int64
    public var sha256: String
  }

  public var dataset: Dataset
  public var entries: [Entry]
}

/// Makes datasets, and checks what a client received against them.
public struct ContentStore: Sendable {
  public let root: URL

  public init(root: URL) { self.root = root }

  public func payload(of dataset: Dataset) -> URL {
    root.appending(path: dataset.folder).appending(path: "payload").appending(path: dataset.payloadName)
  }

  func manifestURL(of dataset: Dataset) -> URL { root.appending(path: dataset.folder).appending(path: "manifest.json") }

  /// Makes the dataset unless it's there already. A manifest is only written once all files are, so an interrupted run
  /// starts again.
  public func prepare(_ dataset: Dataset) throws -> Manifest {
    let fm = FileManager.default
    if let data = try? Data(contentsOf: manifestURL(of: dataset)), let manifest = try? JSONDecoder().decode(Manifest.self, from: data),
      manifest.dataset == dataset
    {
      return manifest
    }
    let folder = root.appending(path: dataset.folder)
    try? fm.removeItem(at: folder)
    let destination = payload(of: dataset)
    var entries: [Manifest.Entry] = []
    for (index, file) in dataset.files.enumerated() {
      let url = file.path.isEmpty ? destination : destination.appending(path: file.path)
      try fm.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
      let seed = UInt64(truncatingIfNeeded: dataset.size) &* 0x9E37_79B9_7F4A_7C15 &+ UInt64(index)
      try Self.write(size: file.size, seed: seed, to: url)
      entries.append(Manifest.Entry(path: file.path, size: file.size, sha256: try Self.sha256(of: url)))
    }
    let manifest = Manifest(dataset: dataset, entries: entries)
    try JSONEncoder().encode(manifest).write(to: manifestURL(of: dataset), options: .atomic)
    return manifest
  }

  /// Writes bytes from SplitMix64, a megabyte at a time.
  static func write(size: Int64, seed: UInt64, to url: URL) throws {
    guard FileManager.default.createFile(atPath: url.path, contents: nil) else { throw InteropError.io("Can't create \(url.path)") }
    let handle = try FileHandle(forWritingTo: url)
    defer { try? handle.close() }
    var state = seed
    var written: Int64 = 0
    var buffer = [UInt8](repeating: 0, count: 1 << 20)
    while written < size {
      let count = Int(min(Int64(buffer.count), size - written))
      buffer.withUnsafeMutableBytes { raw in
        var offset = 0
        while offset < count {
          state &+= 0x9E37_79B9_7F4A_7C15
          var z = state
          z = (z ^ (z >> 30)) &* 0xBF58_476D_1CE4_E5B9
          z = (z ^ (z >> 27)) &* 0x94D0_49BB_1331_11EB
          z ^= z >> 31
          for shift in stride(from: 0, to: 64, by: 8) where offset < count {
            raw[offset] = UInt8(truncatingIfNeeded: z >> UInt64(shift))
            offset += 1
          }
        }
      }
      try handle.write(contentsOf: buffer.prefix(count))
      written += Int64(count)
    }
  }

  static func sha256(of url: URL) throws -> String {
    // Mapped where that's safe, so that a large file isn't read into memory at once.
    Hashing.sha256(try Data(contentsOf: url, options: .mappedIfSafe)).hexString
  }

  /// Compares what arrived in `folder` (the receiver's save folder) with the manifest, file by file, by hash.
  /// - Parameter only: For a link to part of the torrent (BEP 53): the paths it named, and the paths of the files that share
  ///   no piece with them, which mustn't have arrived whole.
  public static func compare(_ manifest: Manifest, receivedIn folder: URL, only: (named: Set<String>, apart: Set<String>)? = nil) -> [String] {
    let payload = folder.appending(path: manifest.dataset.payloadName)
    var problems: [String] = []
    for entry in manifest.entries {
      let url = entry.path.isEmpty ? payload : payload.appending(path: entry.path)
      let shown = entry.path.isEmpty ? manifest.dataset.payloadName : entry.path
      if let only, !only.named.contains(entry.path) {
        if only.apart.contains(entry.path), isWhole(url, entry) { problems.append("\(shown) arrived, but the link didn't name it") }
        continue
      }
      guard let attributes = try? FileManager.default.attributesOfItem(atPath: url.path),
        let size = (attributes[.size] as? NSNumber)?.int64Value
      else {
        problems.append("missing: \(shown)")
        continue
      }
      if size != entry.size {
        problems.append("\(shown): \(size) bytes instead of \(entry.size)")
      } else if (try? sha256(of: url)) != entry.sha256 {
        problems.append("\(shown): different content")
      }
      // Ten are enough to see what's wrong.
      if problems.count >= 10 {
        problems.append("…")
        break
      }
    }
    return problems
  }

  /// Whether a file is there with all of its bytes right.
  static func isWhole(_ url: URL, _ entry: Manifest.Entry) -> Bool {
    let size = ((try? FileManager.default.attributesOfItem(atPath: url.path))?[.size] as? NSNumber)?.int64Value
    return size == entry.size && (try? sha256(of: url)) == entry.sha256
  }
}

public enum InteropError: Error, CustomStringConvertible, Sendable {
  case io(String)
  case client(String)
  case timedOut(String)
  case setup(String)

  public var description: String {
    switch self {
    case .io(let what), .client(let what), .setup(let what): what
    case .timedOut(let what): "Timed out: \(what)"
    }
  }
}
