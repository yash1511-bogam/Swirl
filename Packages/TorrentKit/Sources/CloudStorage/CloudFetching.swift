import Foundation

/// A service that loads a file from a web address by itself, such as Azure Blob Storage. The file's bytes then never pass
/// through this device, so they use none of its data, and none of them can be checked here either.
public protocol CloudAddressFetching: Sendable {
  /// Whether it can load a file of this size this way. It needs the size, to ask for the file in parts.
  func canFetch(size: Int64?) -> Bool
  /// Has the service load `url` into a new file at `path`, never replacing one that's there. Only an address that anyone can
  /// load works: the service gets no sign-in. `progress` hears how many bytes have arrived.
  func fetch(_ url: URL, to path: String, size: Int64, progress: @escaping @Sendable (Int64) -> Void) async throws -> CloudItem
}
