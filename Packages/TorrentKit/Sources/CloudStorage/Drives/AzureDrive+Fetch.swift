import Foundation

/// Azure loads a file from a web address itself, block by block ("Put Block From URL"), and the blocks become the file at
/// once at the end ("Put Block List"), only where nothing has the name yet. Each block is a request of its own that Azure
/// finishes within its time limit even from a slow server, and a few go at once.
extension AzureDrive: CloudAddressFetching {
  /// A blob has at most 50,000 blocks, of up to 4,000 MiB each.
  static let fetchBlocks: Int64 = 50_000
  static let largestFetchBlock: Int64 = 4_000 << 20
  static let smallestFetchBlock: Int64 = 4 << 20
  static let fetchesAtOnce = 4

  func canFetch(size: Int64?) -> Bool {
    guard let size else { return false }
    return size > 0 && size <= Self.fetchBlocks * Self.largestFetchBlock
  }

  func fetch(_ url: URL, to path: String, size: Int64, progress: @escaping @Sendable (Int64) -> Void) async throws -> CloudItem {
    guard canFetch(size: size), ["http", "https"].contains(url.scheme?.lowercased() ?? "") else { throw CloudError.fileTooLarge }
    // As small as the number of blocks allows, in whole MiB.
    let mib: Int64 = 1 << 20
    let least = (size + Self.fetchBlocks - 1) / Self.fetchBlocks
    let blockSize = max(Self.smallestFetchBlock, (least + mib - 1) / mib * mib)
    let count = Int((size + blockSize - 1) / blockSize)
    // Every block of a blob has an ID of the same length, new for each fetch, so that nothing an earlier try left mixes in.
    let tag = String(UUID().uuidString.prefix(8))
    let ids = (0..<count).map { index -> String in
      let number = String(index)
      return Data("swirl-\(tag)-\(String(repeating: "0", count: max(6 - number.count, 0)))\(number)".utf8).base64EncodedString()
    }
    let source = url.absoluteString
    try await withThrowingTaskGroup(of: Int64.self) { group in
      var next = 0, running = 0
      var arrived: Int64 = 0
      while true {
        while next < count, running < Self.fetchesAtOnce {
          let start = Int64(next) * blockSize, end = min(start + blockSize, size), id = ids[next]
          group.addTask { [self] in
            try await send(
              "PUT", path, query: ["comp": "block", "blockid": id],
              headers: ["x-ms-copy-source": source, "x-ms-source-range": "bytes=\(start)-\(end - 1)"], body: Data(), attempts: 3)
            return end - start
          }
          next += 1
          running += 1
        }
        guard let bytes = try await group.next() else { break }
        running -= 1
        arrived += bytes
        progress(arrived)
      }
    }
    let list = "<?xml version=\"1.0\" encoding=\"utf-8\"?><BlockList>" + ids.map { "<Latest>\($0)</Latest>" }.joined() + "</BlockList>"
    do {
      try await send("PUT", path, query: ["comp": "blocklist"], body: Data(list.utf8), isNew: true, attempts: 3)
    } catch CloudError.alreadyExists {
      // An answer that got lost on the way, and the next try found the file there: it's this one if it has the size.
      let head = try await send("HEAD", path)
      guard head.http.value(forHTTPHeaderField: "Content-Length").flatMap(Int64.init) == size else { throw CloudError.alreadyExists(CloudPath.name(path)) }
    }
    return CloudItem(path: path, isFolder: false, size: size, modified: .now)
  }
}
