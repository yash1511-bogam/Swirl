import Foundation

/// What a service says about which version of a file it read, with the bytes: a tag, such as an ETag or a revision, when the
/// file last changed, and how large it is, each as the service puts it, and nil where it says nothing of it. A file that was
/// replaced has another one, also when it's as large as before, so what was checked of a file once holds as long as its reads
/// say the same.
public struct CloudVersion: Sendable, Hashable {
  public var tag: String?
  public var modified: String?
  public var size: Int64?

  public init(tag: String? = nil, modified: String? = nil, size: Int64? = nil) {
    self.tag = tag
    self.modified = modified
    self.size = size
  }

  /// Whether something both say differs, so that they're two versions of the file.
  public func contradicts(_ other: CloudVersion) -> Bool {
    if let tag, let theirs = other.tag, tag != theirs { return true }
    if let modified, let theirs = other.modified, modified != theirs { return true }
    if let size, let theirs = other.size, size != theirs { return true }
    return false
  }

  /// The most a value may have. A server may send anything.
  static let longest = 256

  /// A header's value, if it's one that can be compared.
  static func text(_ value: String?) -> String? {
    guard let value = value?.trimmingCharacters(in: .whitespaces), !value.isEmpty, value.utf8.count <= longest else { return nil }
    return value
  }

  /// What an HTTP answer says: its ETag, or else the version id of S3 or Azure, when the file last changed, and the size at
  /// the end of Content-Range. A weak ETag counts as the strong one it stands for. Nil if it says none of them.
  init?(_ http: HTTPURLResponse) {
    var tag = Self.text(http.value(forHTTPHeaderField: "ETag"))
    if let weak = tag, weak.hasPrefix("W/") { tag = Self.text(String(weak.dropFirst(2))) }
    tag = tag ?? Self.text(http.value(forHTTPHeaderField: "x-amz-version-id")) ?? Self.text(http.value(forHTTPHeaderField: "x-ms-version-id"))
    let modified = Self.text(http.value(forHTTPHeaderField: "Last-Modified"))
    let size = Self.text(http.value(forHTTPHeaderField: "Content-Range")).flatMap(Self.total(ofRange:))
    guard tag != nil || modified != nil || size != nil else { return nil }
    self.init(tag: tag, modified: modified, size: size)
  }

  /// The size of the whole file in a Content-Range such as "bytes 0-99/1234". Nil for "*", and for anything that isn't one.
  static func total(ofRange range: String) -> Int64? {
    guard range.lowercased().hasPrefix("bytes "), let slash = range.lastIndex(of: "/") else { return nil }
    let digits = range[range.index(after: slash)...]
    guard !digits.isEmpty, digits.count <= 18, digits.allSatisfy({ $0.isASCII && $0.isNumber }) else { return nil }
    return Int64(digits)
  }
}

/// Bytes of a file, with the version the service said they're from, where it said one.
public struct CloudBytes: Sendable {
  public var data: Data
  public var version: CloudVersion?

  public init(data: Data, version: CloudVersion? = nil) {
    self.data = data
    self.version = version
  }
}

extension CloudDrive {
  /// For services that don't say which version they read: FTP, SFTP, and files on this device.
  public func readVersioned(_ item: CloudItem, range: Range<Int64>) async throws -> CloudBytes {
    CloudBytes(data: try await read(item, range: range))
  }
}

extension CloudFileReader {
  /// Exactly these bytes, with the version the service said they're from. A service may send less than was asked for at
  /// once, so the rest is asked for again; parts that say different versions are of a file that was replaced meanwhile.
  public static func exactlyVersioned(_ range: Range<Int64>, of item: CloudItem, on drive: any CloudDrive) async throws -> CloudBytes {
    var data = Data()
    data.reserveCapacity(range.count)
    var version: CloudVersion?
    while data.count < range.count {
      try Task.checkCancellation()
      let part = try await drive.readVersioned(item, range: range.lowerBound + Int64(data.count)..<range.upperBound)
      // Nothing more before the end, or more than was asked for: it isn't the file that was listed anymore.
      guard !part.data.isEmpty, data.count + part.data.count <= range.count else { throw CloudError.changedMeanwhile(item.name) }
      if let known = version, let stated = part.version, known.contradicts(stated) { throw CloudError.changedMeanwhile(item.name) }
      version = version ?? part.version
      data += part.data
    }
    return CloudBytes(data: data, version: version)
  }
}
