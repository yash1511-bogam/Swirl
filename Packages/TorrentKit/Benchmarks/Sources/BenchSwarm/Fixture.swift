import BenchKit
import Foundation
import TorrentCore

/// The content of a scenario: its files, how it's cut into pieces, and what's in it. The same spec always makes the same
/// torrent, with the same info hash.
public struct FixtureSpec: Codable, Sendable, Hashable {
  public struct File: Codable, Sendable, Hashable {
    /// Inside the torrent's folder. A single file has only its name.
    public var path: [String]
    public var length: Int64

    public init(path: [String], length: Int64) {
      self.path = path
      self.length = length
    }
  }

  /// The folder's name; a torrent with one file takes that file's name instead.
  public var name: String
  public var files: [File]
  public var pieceLength: Int
  public var format: TorrentCreator.Format
  public var content: ContentGenerator.Kind
  public var seed: UInt64

  public init(name: String, files: [File], pieceLength: Int, format: TorrentCreator.Format = .v1, content: ContentGenerator.Kind = .random, seed: UInt64) {
    self.name = name
    self.files = files
    self.pieceLength = pieceLength
    self.format = format
    self.content = content
    self.seed = seed
  }

  /// One file, as a torrent of its own.
  public static func single(_ name: String, length: Int64, pieceLength: Int? = nil, format: TorrentCreator.Format = .v1,
    content: ContentGenerator.Kind = .random, seed: UInt64) -> FixtureSpec
  {
    FixtureSpec(
      name: name, files: [File(path: [name], length: length)], pieceLength: pieceLength ?? TorrentCreator.recommendedPieceLength(totalSize: length),
      format: format, content: content, seed: seed)
  }

  public var isSingleFile: Bool { files.count == 1 && files[0].path.count == 1 }
  public var totalSize: Int64 { files.reduce(0) { $0 + $1.length } }
  public var torrentName: String { isSingleFile ? files[0].path[0] : name }

  /// The order `TorrentCreator` puts files in: by the bytes of their paths, which is also the order of a v2 file tree.
  public var orderedFiles: [File] {
    files.sorted { Array($0.path.joined(separator: "\u{0}").utf8).lexicographicallyPrecedes(Array($1.path.joined(separator: "\u{0}").utf8)) }
  }

  public func generator(for path: [String]) -> ContentGenerator { ContentGenerator(kind: content, seed: seed, path: path) }

  public enum Problem: Error, CustomStringConvertible {
    case invalid(String)
    public var description: String {
      switch self {
      case .invalid(let why): "The scenario's content can't be made: \(why)"
      }
    }
  }

  /// Only what a torrent can have, and only names that stay as they are on any disk.
  public func validate() throws {
    guard !files.isEmpty, files.count <= 1_000_000 else { throw Problem.invalid("\(files.count) files") }
    guard pieceLength >= 16 * 1024, pieceLength <= 1 << 28, pieceLength & (pieceLength - 1) == 0 else {
      throw Problem.invalid("a piece length of \(pieceLength)")
    }
    guard totalSize > 0, totalSize < 1 << 50 else { throw Problem.invalid("\(totalSize) bytes") }
    for name in [name] + files.flatMap(\.path) {
      guard !name.isEmpty, name != ".", name != "..", !name.contains("/"), !name.contains("\u{0}"), name.utf8.count <= 200,
        PathSanitizer.component(name) == name
      else { throw Problem.invalid("the name “\(name)”") }
    }
    guard files.allSatisfy({ $0.length >= 0 && !$0.path.isEmpty }) else { throw Problem.invalid("a file without a name or length") }
    guard Set(files.map(\.path)).count == files.count else { throw Problem.invalid("two files with the same name") }
    let pieces = (totalSize + Int64(pieceLength) - 1) / Int64(pieceLength)
    guard pieces <= Int64(TorrentInfo.maximumPieces) else { throw Problem.invalid("\(pieces) pieces") }
  }
}

/// Makes the torrent for a spec without the files having to be on a disk, exactly as `TorrentCreator` would from them.
public enum FixtureBuilder {
  public static let createdBy = "Swirl benchmarks"

  /// A stretch of the v1 piece space: part of a file, or padding.
  struct Segment: Sendable {
    /// Into `orderedFiles`, or nil for padding.
    var file: Int?
    var start: Int64
    var length: Int64
  }

  /// - Parameter announce: A tracker in the torrent itself, outside the info dictionary, for clients that only find peers there.
  public static func torrent(for spec: FixtureSpec, announce: String? = nil) async throws -> Data {
    try spec.validate()
    let files = spec.orderedFiles
    let usesV1 = spec.format != .v2, usesV2 = spec.format != .v1
    var info: [Data: BencodeValue] = [Data("name".utf8): .string(spec.torrentName), Data("piece length".utf8): .int(spec.pieceLength)]

    if usesV1 {
      var segments: [Segment] = []
      var entries: [BencodeValue] = []
      var offset: Int64 = 0
      for (index, file) in files.enumerated() {
        segments.append(Segment(file: index, start: offset, length: file.length))
        offset += file.length
        entries.append(["length": .integer(file.length), "path": .list(file.path.map(BencodeValue.string))])
        // Hybrid torrents start every file on a piece, with BEP 47 padding in between.
        if spec.format == .hybrid, index < files.count - 1 {
          let remainder = Int(file.length % Int64(spec.pieceLength))
          if remainder != 0 {
            let pad = spec.pieceLength - remainder
            segments.append(Segment(file: nil, start: offset, length: Int64(pad)))
            offset += Int64(pad)
            entries.append(["attr": "p", "length": .integer(Int64(pad)), "path": .list([".pad", .string(String(pad))])])
          }
        }
      }
      info[Data("pieces".utf8)] = .bytes(await v1Hashes(spec, files: files, segments: segments, span: offset))
      if spec.isSingleFile {
        info[Data("length".utf8)] = .integer(files[0].length)
      } else {
        info[Data("files".utf8)] = .list(entries)
      }
    }

    var layers: [Data: Data] = [:]
    if usesV2 {
      var tree: [Data: BencodeValue] = [:]
      let roots = await v2Roots(spec, files: files)
      for (index, file) in files.enumerated() {
        var entry: [Data: BencodeValue] = [Data("length".utf8): .integer(file.length)]
        if let root = roots[index] {
          entry[Data("pieces root".utf8)] = .bytes(root.root)
          if let layer = root.layer { layers[root.root] = layer }
        }
        insert(into: &tree, path: file.path, leaf: .dictionary([Data(): .dictionary(entry)]))
      }
      info[Data("meta version".utf8)] = 2
      info[Data("file tree".utf8)] = .dictionary(tree)
    }

    var root: [Data: BencodeValue] = [Data("info".utf8): .dictionary(info), Data("created by".utf8): .string(createdBy)]
    if let announce { root[Data("announce".utf8)] = .string(announce) }
    if !layers.isEmpty { root[Data("piece layers".utf8)] = .dictionary(layers.mapValues { .bytes($0) }) }
    return Bencode.encode(.dictionary(root))
  }

  /// The same torrent with a tracker in it. The info dictionary stays as it is, and so does the info hash.
  public static func adding(tracker: String, to torrent: Data) throws -> Data {
    var metainfo = try Metainfo(data: torrent)
    metainfo.trackerTiers = [[tracker]]
    return metainfo.encoded()
  }

  // MARK: v1

  static func v1Hashes(_ spec: FixtureSpec, files: [FixtureSpec.File], segments: [Segment], span: Int64) async -> Data {
    let length = spec.pieceLength
    let count = Int((span + Int64(length) - 1) / Int64(length))
    let lastSize = Int(span - Int64(count - 1) * Int64(length))
    if spec.content == .zeros {
      // Every full piece is the same, so it's hashed once.
      let full = Hashing.sha1(Data(count: length)), last = Hashing.sha1(Data(count: lastSize))
      var pieces = Data(capacity: count * 20)
      for _ in 0..<(count - 1) { pieces.append(full) }
      pieces.append(last)
      return pieces
    }
    let generators = files.map { spec.generator(for: $0.path) }
    // About 64 MB for each task, so that every core has something to do.
    let batch = max(1, (64 << 20) / length)
    return await withTaskGroup(of: (Int, Data).self) { group in
      for first in stride(from: 0, to: count, by: batch) {
        group.addTask {
          var hashes = Data(capacity: batch * 20)
          var buffer = Data(count: length)
          for piece in first..<min(first + batch, count) {
            let start = Int64(piece) * Int64(length)
            let size = Int(min(Int64(length), span - start))
            buffer.withUnsafeMutableBytes { raw in
              fill(UnsafeMutableRawBufferPointer(rebasing: raw[0..<size]), spanOffset: start, segments: segments, generators: generators)
            }
            hashes.append(Hashing.sha1(buffer.prefix(size)))
          }
          return (first, hashes)
        }
      }
      var parts: [(Int, Data)] = []
      for await part in group { parts.append(part) }
      return parts.sorted { $0.0 < $1.0 }.reduce(into: Data(capacity: count * 20)) { $0.append($1.1) }
    }
  }

  /// Fills `buffer` with the piece space from `spanOffset` on: file content, or zeros for padding.
  static func fill(_ buffer: UnsafeMutableRawBufferPointer, spanOffset: Int64, segments: [Segment], generators: [ContentGenerator]) {
    var position = 0
    var offset = spanOffset
    // The last segment that starts at or before the offset.
    var low = 0, high = segments.count - 1
    while low < high {
      let middle = (low + high + 1) / 2
      if segments[middle].start <= offset { low = middle } else { high = middle - 1 }
    }
    var index = low
    while position < buffer.count, index < segments.count {
      let segment = segments[index]
      let within = offset - segment.start
      let take = within < 0 ? 0 : Int(min(Int64(buffer.count - position), segment.length - within))
      if take > 0 {
        let part = UnsafeMutableRawBufferPointer(rebasing: buffer[position..<(position + take)])
        if let file = segment.file { generators[file].fill(part, at: within) } else { part.initializeMemory(as: UInt8.self, repeating: 0) }
        position += take
        offset += Int64(take)
      }
      index += 1
    }
  }

  // MARK: v2

  struct FileRoot: Sendable {
    var root: Data
    /// The piece layer, for files with more than one piece.
    var layer: Data?
  }

  /// Each file's Merkle root (BEP 52), nil for empty files.
  static func v2Roots(_ spec: FixtureSpec, files: [FixtureSpec.File]) async -> [FileRoot?] {
    let length = spec.pieceLength
    let blocksPerPiece = length / Merkle.blockSize
    // Hashes of a whole piece of the file, from its leaves.
    let pieceRoots: [[Data]] = await withTaskGroup(of: (Int, [Data]).self) { group in
      for (index, file) in files.enumerated() where file.length > Int64(length) {
        group.addTask {
          let generator = spec.generator(for: file.path)
          let count = Int((file.length + Int64(length) - 1) / Int64(length))
          var roots: [Data] = []
          roots.reserveCapacity(count)
          var memo: [Int: Data] = [:]
          for chunk in 0..<count {
            let start = Int64(chunk) * Int64(length)
            let size = Int(min(Int64(length), file.length - start))
            if spec.content == .zeros, let known = memo[size] {
              roots.append(known)
              continue
            }
            let root = Merkle.root(of: Merkle.leafHashes(of: generator.bytes(at: start, count: size)), width: blocksPerPiece)
            if spec.content == .zeros { memo[size] = root }
            roots.append(root)
          }
          return (index, roots)
        }
      }
      var result = [[Data]](repeating: [], count: files.count)
      for await (index, roots) in group { result[index] = roots }
      return result
    }
    var roots: [FileRoot?] = []
    for (index, file) in files.enumerated() {
      if file.length == 0 {
        roots.append(nil)
      } else if file.length <= Int64(length) {
        let leaves = Merkle.leafHashes(of: spec.generator(for: file.path).bytes(at: 0, count: Int(file.length)))
        roots.append(FileRoot(root: Merkle.root(of: leaves, width: Merkle.nextPowerOfTwo(leaves.count)), layer: nil))
      } else {
        let layer = pieceRoots[index]
        let root = Merkle.root(of: layer, width: Merkle.nextPowerOfTwo(layer.count), padding: Merkle.zeroSubtreeHash(leafCount: blocksPerPiece))
        roots.append(FileRoot(root: root, layer: layer.reduce(into: Data(capacity: layer.count * 32)) { $0.append($1) }))
      }
    }
    return roots
  }

  private static func insert(into tree: inout [Data: BencodeValue], path: [String], leaf: BencodeValue) {
    guard let first = path.first else { return }
    let key = Data(first.utf8)
    if path.count == 1 {
      tree[key] = leaf
      return
    }
    var child = tree[key]?.dictionary ?? [:]
    insert(into: &child, path: Array(path.dropFirst()), leaf: leaf)
    tree[key] = .dictionary(child)
  }
}

/// A fixture's torrent, read back the way the engine reads it, with its content at hand for the simulated peers.
public struct Fixture: Sendable {
  public let spec: FixtureSpec
  public let torrent: Data
  public let info: TorrentInfo
  public let layout: StorageLayout
  /// For each of the torrent's files, nil for padding.
  private let generators: [ContentGenerator?]

  public init(spec: FixtureSpec, torrent: Data) throws {
    let metainfo = try Metainfo(data: torrent)
    self.spec = spec
    self.torrent = torrent
    info = metainfo.info
    layout = StorageLayout(info: metainfo.info)
    generators = metainfo.info.files.map { $0.isPadding ? nil : spec.generator(for: $0.path) }
  }

  public var pieceCount: Int { info.pieceCount }
  public var infoHash: Data { info.infoHashes.wire }

  /// Whether a handshake is for this torrent: the v1 hash, or the shortened v2 hash of a hybrid.
  public func matches(_ hash: Data) -> Bool { info.infoHashes.matches(wireHash: hash) }

  /// The bytes of part of a piece, as a peer that has it sends them.
  public func fill(_ buffer: UnsafeMutableRawBufferPointer, piece: Int, offset: Int) {
    var position = 0
    for slice in layout.slices(piece: piece, offset: offset, length: buffer.count) where position < buffer.count {
      let part = UnsafeMutableRawBufferPointer(rebasing: buffer[position..<min(position + slice.length, buffer.count)])
      if let generator = generators[slice.fileIndex] { generator.fill(part, at: slice.fileOffset) } else {
        part.initializeMemory(as: UInt8.self, repeating: 0)
      }
      position += slice.length
    }
    if position < buffer.count {
      UnsafeMutableRawBufferPointer(rebasing: buffer[position...]).initializeMemory(as: UInt8.self, repeating: 0)
    }
  }

  /// Whether the bytes of a whole piece are what the torrent says they are.
  public func verify(piece: Int, data: Data) -> Bool { info.verify(piece: piece, data: data) ?? false }
}
