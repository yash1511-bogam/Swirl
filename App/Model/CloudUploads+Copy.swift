import CloudStorage
import Foundation

/// Copies between connections, or within one whose service can't copy by itself, go through this device as uploads.
/// They're read a few megabytes at a time, counted in the app's memory, and the writer at the other end compares what
/// arrived with what was sent, as for every upload. They're in the list of uploads, with their progress, and can be stopped,
/// tried again and continued like the others. Nothing at the destination is ever replaced: a name that's taken gets a number.
extension CloudUploads {
  /// How a copy went.
  struct CopyOutcome: Sendable {
    /// Copied at the service, which took no time on this device.
    var atService = 0
    /// Files that go through this device, in the list of uploads.
    var queued = 0
  }

  /// Copies files and folders to a folder of any connection. Within one whose service copies by itself, that's done there.
  /// - Throws: `CloudError.tooManyFiles` for folders with more than `CloudWalk.most` files, and what the services say.
  func copy(_ items: [CloudItem], from account: UUID, to destination: CloudLocation, cloud: CloudStore) async throws -> CopyOutcome {
    // A server's files go through the server, which copies at the service where it can and otherwise uploads them itself.
    if let server { return try await server.copyInCloud(items, from: account, to: destination) }
    guard let drive = cloud.drive(account) else { throw CloudError.connectionRemoved }
    var outcome = CopyOutcome(), through: [CloudItem] = []
    for item in items {
      if item.isFolder, destination.account == account, destination.path == item.path || destination.path.hasPrefix(item.path + "/") {
        throw CloudError.intoItself
      }
      guard destination.account == account, drive.capabilities.contains(.copy) else {
        through.append(item)
        continue
      }
      do {
        _ = try await Task.detached { try await drive.copy(item, to: destination.path) }.value
        outcome.atService += 1
      } catch CloudError.unsupported {
        // An SFTP server without "copy-data", for one.
        through.append(item)
      }
    }
    guard !through.isEmpty else { return outcome }
    var copies: [(source: CloudLocation, size: Int64, place: CloudLocation)] = []
    for item in through {
      guard item.isFolder else {
        copies.append((CloudLocation(account: account, path: item.path), item.size ?? 0, CloudLocation(account: destination.account, path: CloudPath.join(destination.path, item.name))))
        continue
      }
      // The folder goes inside the destination with its name, and everything in it the same way below that.
      let most = CloudWalk.most - copies.count
      let inside = try await Task.detached { try await drive.everything(in: item.path, most: most) }.value
      let parent = CloudPath.parent(item.path)
      for file in inside where !file.isFolder && !file.name.hasSuffix(".part") {
        let relative = parent.isEmpty ? file.path : String(file.path.dropFirst(parent.count + 1))
        copies.append((CloudLocation(account: account, path: file.path), file.size ?? 0, CloudLocation(account: destination.account, path: CloudPath.join(destination.path, relative))))
      }
    }
    add(copies: copies)
    outcome.queued = copies.count
    return outcome
  }
}

/// Where an upload's bytes come from: a file on this device, or one in cloud storage that's copied through it. Only the one
/// task that sends the file uses it.
final class UploadSource: @unchecked Sendable {
  /// What a copy has instead of a file on this device. Nothing opens or deletes it.
  static let noFile = URL(filePath: "/dev/null")

  let size: Int64
  let modified: Date?
  private let file: FileHandle?
  private let reader: CloudFileReader?

  private init(size: Int64, modified: Date?, file: FileHandle?, reader: CloudFileReader?) {
    self.size = size
    self.modified = modified
    self.file = file
    self.reader = reader
  }

  /// - Parameters:
  ///   - source: The file in cloud storage that's copied, if it's a copy, and `drive` its connection.
  static func open(_ file: URL, copying source: CloudLocation?, from drive: (any CloudDrive)?, name: String) async throws -> UploadSource {
    guard let source else {
      guard let handle = try? FileHandle(forReadingFrom: file), let end = try? handle.seekToEnd() else { throw CloudError.fileMissing(name) }
      let modified = (try? FileManager.default.attributesOfItem(atPath: file.path))?[.modificationDate] as? Date
      return UploadSource(size: Int64(end), modified: modified, file: handle, reader: nil)
    }
    guard let drive else { throw CloudError.connectionRemoved }
    // As it is now. One that changed since it was added is copied as it is now, from its start.
    let parent = CloudPath.parent(source.path)
    guard let item = try await drive.list(parent).first(where: { $0.path == source.path && !$0.isFolder }) else {
      throw CloudError.notFound(CloudPath.name(source.path))
    }
    guard let size = item.size else { throw CloudError.server(String(localized: "The service doesn’t say how large this file is, so it can’t be copied.")) }
    return UploadSource(size: size, modified: item.modified, file: nil, reader: CloudFileReader(item, on: drive, size: size))
  }

  func seek(to offset: Int64) async throws {
    if let file { try file.seek(toOffset: UInt64(max(offset, 0))) } else { await reader?.seek(to: offset) }
  }

  /// Nil or empty at the end.
  func read(upToCount count: Int) async throws -> Data? {
    if let file { return try file.read(upToCount: count) }
    return try await reader?.read(upTo: count)
  }

  func close() {
    try? file?.close()
    if let reader { Task { await reader.close() } }
  }
}
