@_exported import Android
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

/// Reading a response in pieces, which Foundation doesn't have on Android. Like the real one, whoever asks sees what
/// kind of thing it is before all of it has arrived.
extension URLSession {
  struct AsyncBytes: AsyncSequence {
    typealias Element = UInt8
    struct Handle { let cancel: @Sendable () -> Void }
    struct AsyncIterator: AsyncIteratorProtocol {
      var chunks: AsyncThrowingStream<Data, any Error>.Iterator
      var chunk = Data().makeIterator()
      mutating func next() async throws -> UInt8? {
        while true {
          if let byte = chunk.next() { return byte }
          guard let more = try await chunks.next() else { return nil }
          chunk = more.makeIterator()
        }
      }
    }
    let task: Handle
    fileprivate let chunks: AsyncThrowingStream<Data, any Error>
    func makeAsyncIterator() -> AsyncIterator { AsyncIterator(chunks: chunks.makeAsyncIterator()) }
  }

  func bytes(from url: URL) async throws -> (AsyncBytes, URLResponse) {
    let (chunks, continuation) = AsyncThrowingStream<Data, any Error>.makeStream()
    let receiver = Receiver(continuation)
    let session = URLSession(configuration: configuration, delegate: receiver, delegateQueue: nil)
    let task = session.dataTask(with: url)
    let response = try await withCheckedThrowingContinuation { waiting in
      receiver.response.withLock { $0 = waiting }
      task.resume()
    }
    session.finishTasksAndInvalidate()
    return (AsyncBytes(task: .init { task.cancel() }, chunks: chunks), response)
  }

  private final class Receiver: NSObject, URLSessionDataDelegate, @unchecked Sendable {
    let response = Locked<CheckedContinuation<URLResponse, any Error>?>(nil)
    private let chunks: AsyncThrowingStream<Data, any Error>.Continuation
    init(_ chunks: AsyncThrowingStream<Data, any Error>.Continuation) { self.chunks = chunks }

    private func answer(_ result: Result<URLResponse, any Error>) {
      let waiting = response.withLock { value in
        defer { value = nil }
        return value
      }
      waiting?.resume(with: result)
    }

    func urlSession(
      _ session: URLSession, dataTask: URLSessionDataTask, didReceive response: URLResponse,
      completionHandler: @escaping @Sendable (URLSession.ResponseDisposition) -> Void
    ) {
      answer(.success(response))
      completionHandler(.allow)
    }
    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive data: Data) { chunks.yield(data) }
    func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: (any Error)?) {
      answer(.failure(error ?? URLError(.badServerResponse)))
      chunks.finish(throwing: error)
    }
  }
}
