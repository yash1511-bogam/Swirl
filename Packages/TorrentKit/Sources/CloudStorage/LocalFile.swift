#if canImport(Darwin)
import Darwin
#elseif canImport(Android)
import Android
#elseif canImport(Glibc)
import Glibc
#endif
import Foundation

/// One file on this device, which `CloudPlayback` can give out the way it does with one from the cloud: only on this device, and only to who knows its address.
public struct LocalFile: CloudDrive {
  private let file: URL
  public let item: CloudItem

  public init(_ file: URL) throws {
    self.file = file
    let size = try FileManager.default.attributesOfItem(atPath: file.path)[.size] as? Int64 ?? 0
    item = CloudItem(path: file.lastPathComponent, isFolder: false, size: size)
  }

  public func read(_ item: CloudItem, range: Range<Int64>) async throws -> Data {
    let handle = try FileHandle(forReadingFrom: file)
    defer { try? handle.close() }
    try handle.seek(toOffset: UInt64(range.lowerBound))
    return try handle.read(upToCount: Int(range.upperBound - range.lowerBound)) ?? Data()
  }

  public func list(_ path: String) async throws -> [CloudItem] { [item] }
  public func createFolder(_ path: String) async throws { throw CloudError.readOnly }
  public func delete(_ item: CloudItem) async throws { throw CloudError.readOnly }
  public func write(to path: String, size: Int64?, resuming checkpoint: CloudCheckpoint?, progress: @escaping @Sendable (Int64) -> Void) async throws
    -> any CloudWriter
  { throw CloudError.readOnly }
}

/// A file on this device that's still arriving, from its start to its end. Whoever wants what isn't there yet waits for it.
public struct GrowingFile: CloudDrive {
  private let file: FileHandle
  public let item: CloudItem

  /// - Parameter size: How large it will be.
  public init(_ file: FileHandle, named name: String, size: Int64) {
    self.file = file
    item = CloudItem(path: name, isFolder: false, size: size)
  }

  public func read(_ item: CloudItem, range: Range<Int64>) async throws -> Data {
    // Several parts can be read at once, so none of them may move the file's position.
    let descriptor = file.fileDescriptor, count = Int(range.upperBound - range.lowerBound)
    let deadline = ContinuousClock.now + .seconds(600)
    while ContinuousClock.now < deadline {
      var data = Data(count: count)
      let read = data.withUnsafeMutableBytes { buffer -> Int in
        var done = 0
        while done < count {
          let more = pread(descriptor, buffer.baseAddress! + done, count - done, off_t(range.lowerBound) + off_t(done))
          guard more > 0 else { break }
          done += more
        }
        return done
      }
      if read == count { return data }
      try await Task.sleep(for: .milliseconds(300))
    }
    throw CloudError.busy
  }

  public func list(_ path: String) async throws -> [CloudItem] { [item] }
  public func createFolder(_ path: String) async throws { throw CloudError.readOnly }
  public func delete(_ item: CloudItem) async throws { throw CloudError.readOnly }
  public func write(to path: String, size: Int64?, resuming checkpoint: CloudCheckpoint?, progress: @escaping @Sendable (Int64) -> Void) async throws
    -> any CloudWriter
  { throw CloudError.readOnly }
}
