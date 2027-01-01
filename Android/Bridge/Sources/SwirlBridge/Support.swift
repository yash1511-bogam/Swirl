#if os(Android)
@_exported import Android
#elseif os(Linux)
@_exported import Glibc
#endif
import CloudStorage
import Foundation
import Observation
import TorrentEngine

// What the shared model expects from the app around it.

enum AppContainer { static func current(_ path: String) -> String { path } }

/// Android gives access to folders on its own.
enum FolderAccess {
  nonisolated(unsafe) static var defaultDownloadsFolder = URL.temporaryDirectory
  static func remember(_ url: URL) {}
  static func bookmark(for url: URL) -> Data? { nil }
  static func open(_ bookmark: Data) -> URL? { nil }
}

@MainActor
enum FilesApp { static func show(_ url: URL) { Events.send("reveal", ["path": url.path]) } }

/// Finished downloads are moved on the same disk, or copied when that isn't possible.
enum MediaFileSaver {
  static func save(_ file: FileHandle, named name: String, in folder: URL) async throws -> URL {
    defer { try? file.close() }
    try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    let ending = (name as NSString).pathExtension, base = ending.isEmpty ? name : (name as NSString).deletingPathExtension
    // Until it's complete, its name says so.
    let part = folder.appending(path: "\(name).\(UUID().uuidString.prefix(8)).part", directoryHint: .notDirectory)
    let output = open(part.path, O_WRONLY | O_CREAT | O_EXCL | O_CLOEXEC, 0o644)
    guard output >= 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
    defer { close(output) }
    func fail() -> POSIXError {
      let code = POSIXErrorCode(rawValue: errno) ?? .EIO
      unlink(part.path)
      return POSIXError(code)
    }
    while true {
      let count = sendfile(output, file.fileDescriptor, nil, 16 << 20)
      if count < 0, errno != EINTR { throw fail() }
      if count == 0 { break }
    }
    for number in 1..<10_000 {
      let title = number == 1 ? base : "\(base) \(number)"
      let url = folder.appending(path: ending.isEmpty ? title : "\(title).\(ending)", directoryHint: .notDirectory)
      if FileManager.default.fileExists(atPath: url.path) { continue }
      if rename(part.path, url.path) == 0 { return url }
      if errno != EEXIST { throw fail() }
    }
    throw fail()
  }
}

/// A small lock-protected value usable from any thread.
final class Locked<Value: Sendable>: @unchecked Sendable {
  private var value: Value
  private let lock = NSLock()
  init(_ value: Value) { self.value = value }
  func withLock<R>(_ body: (inout Value) -> R) -> R { lock.withLock { body(&value) } }
}

extension URL {
  /// Only Apple's sandbox needs these.
  func startAccessingSecurityScopedResource() -> Bool { false }
  func stopAccessingSecurityScopedResource() {}
}
