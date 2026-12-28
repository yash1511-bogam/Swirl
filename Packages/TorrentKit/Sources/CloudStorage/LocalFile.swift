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
