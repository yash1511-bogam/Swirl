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
}

@MainActor
enum FilesApp { static func show(_ url: URL) { Events.send("reveal", ["path": url.path]) } }

/// Finished downloads are moved on the same disk, or copied when that isn't possible.
enum MediaFileSaver {
  static func save(_ file: FileHandle, named name: String, in folder: URL) async throws -> URL {
    defer { try? file.close() }
    try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    let ending = (name as NSString).pathExtension, base = ending.isEmpty ? name : (name as NSString).deletingPathExtension
    var number = 1, output: Int32
    var url: URL
    repeat {
      let title = number == 1 ? base : "\(base) \(number)"
      url = folder.appending(path: ending.isEmpty ? title : "\(title).\(ending)", directoryHint: .notDirectory)
      output = open(url.path, O_WRONLY | O_CREAT | O_EXCL | O_CLOEXEC, 0o644)
      number += 1
    } while output < 0 && errno == EEXIST && number < 10_000
    guard output >= 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
    defer { close(output) }
    while true {
      let count = sendfile(output, file.fileDescriptor, nil, 16 << 20)
      if count == 0 { return url }
      if count < 0, errno != EINTR {
        let code = POSIXErrorCode(rawValue: errno) ?? .EIO
        unlink(url.path)
        throw POSIXError(code)
      }
    }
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

/// Files on their way to the cloud, one after another.
@Observable
@MainActor
final class CloudUploads {
  struct Item: Identifiable {
    let id = UUID()
    var file: URL
    var location: CloudLocation
    var size: Int64
    var sent: Int64 = 0
    var problem: String?
  }

  private(set) var items: [Item] = []
  /// Goes up with every finished file, so the browser knows to look again.
  private(set) var finished = 0
  @ObservationIgnored private var task: Task<Void, Never>?
  @ObservationIgnored private var current: (id: UUID, task: Task<Void, any Error>)?
  @ObservationIgnored private let cloud: CloudStore

  init(cloud: CloudStore) { self.cloud = cloud }

  /// Adds files, and folders with everything in them.
  func add(_ urls: [URL], to folder: CloudLocation) {
    for url in urls {
      var isFolder: ObjCBool = false
      guard FileManager.default.fileExists(atPath: url.path, isDirectory: &isFolder) else { continue }
      var names = [url.lastPathComponent], root = url.deletingLastPathComponent()
      if isFolder.boolValue {
        names = ((FileManager.default.enumerator(atPath: url.path)?.allObjects as? [String]) ?? []).filter { !$0.split(separator: "/").contains { $0.hasPrefix(".") } }
        root = url
      }
      for name in names {
        let file = root.appending(path: name)
        guard let details = try? FileManager.default.attributesOfItem(atPath: file.path), details[.type] as? FileAttributeType == .typeRegular else { continue }
        let target = isFolder.boolValue ? CloudPath.join(url.lastPathComponent, name) : name
        items.append(
          Item(
            file: file, location: CloudLocation(account: folder.account, path: CloudPath.join(folder.path, target)),
            size: (details[.size] as? NSNumber)?.int64Value ?? 0))
      }
    }
    start()
  }

  func retry(_ id: UUID) {
    update(id) {
      $0.problem = nil
      $0.sent = 0
    }
    start()
  }

  func remove(_ id: UUID) {
    if current?.id == id { current?.task.cancel() }
    items.removeAll { $0.id == id }
  }

  func removeAll(in account: UUID) { for item in items where item.location.account == account { remove(item.id) } }

  private func start() {
    guard task == nil else { return }
    task = Task {
      while let item = items.first(where: { $0.problem == nil }) { await upload(item) }
      task = nil
    }
  }

  private func upload(_ item: Item) async {
    guard let drive = cloud.drive(item.location.account) else { return remove(item.id) }
    let report: @Sendable (Int64) -> Void = { [weak self] sent in Task { @MainActor in self?.update(item.id) { $0.sent = sent } } }
    let work = Task.detached {
      let parent = CloudPath.parent(item.location.path)
      let taken: [String]
      do { taken = try await drive.list(parent).map(\.name) } catch CloudError.notFound { taken = [] }
      let path = CloudPath.join(parent, CloudPath.available(CloudPath.name(item.location.path), among: taken))
      try await drive.upload(item.file, to: path, progress: report)
    }
    current = (item.id, work)
    do {
      try await work.value
      items.removeAll { $0.id == item.id }
      finished += 1
    } catch {
      update(item.id) { $0.problem = error.localizedDescription }
    }
    current = nil
  }

  private func update(_ id: UUID, _ change: (inout Item) -> Void) {
    if let index = items.firstIndex(where: { $0.id == id }) { change(&items[index]) }
  }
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
