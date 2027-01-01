import BenchKit
import Darwin
import Foundation
import TorrentCore

/// Torrents and files of the scenarios, made once and kept in the workspace's cache by what they're made from.
public struct FixtureStore: Sendable {
  public let workspace: Workspace

  public init(workspace: Workspace) { self.workspace = workspace }

  /// The torrent for a spec.
  public func torrent(_ spec: FixtureSpec) async throws -> URL {
    let url = workspace.cache.appending(path: "torrents/\(Workspace.key(spec)).torrent")
    if let data = try? Data(contentsOf: url), (try? Fixture(spec: spec, torrent: data)) != nil { return url }
    let data = try await FixtureBuilder.torrent(for: spec)
    try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
    try data.write(to: url, options: .atomic)
    return url
  }

  public func fixture(_ spec: FixtureSpec) async throws -> Fixture {
    try Fixture(spec: spec, torrent: try Data(contentsOf: try await torrent(spec)))
  }

  /// The files themselves, for a torrent that's seeded or checked. Returns the folder to save into: the torrent's own
  /// file or folder is inside it.
  public func materialized(_ spec: FixtureSpec) throws -> URL {
    try spec.validate()
    let folder = workspace.cache.appending(path: "data/\(Workspace.key(spec))", directoryHint: .isDirectory)
    if Workspace.isComplete(folder) { return folder }
    Workspace.remove(folder)
    if spec.content == .random { try workspace.requireSpace(spec.totalSize, for: "The content of “\(spec.torrentName)”") }
    let base = spec.isSingleFile ? folder : folder.appending(path: spec.name, directoryHint: .isDirectory)
    for file in spec.files {
      let url = file.path.reduce(base) { $0.appending(path: $1) }
      switch spec.content {
      case .zeros: try Workspace.makeSparseFile(at: url, length: file.length)
      case .random: try Self.write(spec.generator(for: file.path), length: file.length, to: url)
      }
    }
    try Workspace.markComplete(folder)
    return folder
  }

  /// Writes a file's content in parts of 8 MB.
  static func write(_ generator: ContentGenerator, length: Int64, to url: URL) throws {
    try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
    let descriptor = open(url.path, O_WRONLY | O_CREAT | O_TRUNC | O_CLOEXEC, 0o644)
    guard descriptor >= 0 else { throw WorkspaceProblem.io("creating \(url.lastPathComponent)", errno) }
    defer { close(descriptor) }
    var buffer = Data(count: 8 << 20)
    var offset: Int64 = 0
    while offset < length {
      let size = Int(min(Int64(buffer.count), length - offset))
      let written = buffer.withUnsafeMutableBytes { raw -> Int in
        let part = UnsafeMutableRawBufferPointer(rebasing: raw[0..<size])
        generator.fill(part, at: offset)
        var done = 0
        while done < size {
          let count = pwrite(descriptor, part.baseAddress! + done, size - done, off_t(offset) + off_t(done))
          if count < 0, errno == EINTR { continue }
          guard count > 0 else { return -1 }
          done += count
        }
        return done
      }
      guard written == size else { throw WorkspaceProblem.io("writing \(url.lastPathComponent)", errno) }
      offset += Int64(size)
    }
    guard fsync(descriptor) == 0 else { throw WorkspaceProblem.io("saving \(url.lastPathComponent)", errno) }
  }
}
