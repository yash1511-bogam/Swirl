#if os(Android) || os(Linux)
import Crypto
import CryptoExtras
#else
import CryptoKit
#endif
import Foundation

/// Renaming, moving and copying at the service, links and searching. Blob storage can't rename either: a blob gets another
/// name by being copied to it at the service (Copy Blob) and deleted where it was.
extension AzureDrive {
  var capabilities: CloudCapabilities { [.rename, .move, .copy, .share, .search] }
  /// A link signed with the account's key can't be taken back before it ends, except by changing the key, so none lasts for ever.
  var linkLifetimes: [CloudLinkLifetime] { [.day, .hour, .week, .month] }

  func rename(_ item: CloudItem, to name: String) async throws -> CloudItem {
    guard let path = try renamedPath(item, to: name) else { return item }
    return try await relocate(item, to: path, keepingOriginal: false)
  }

  func move(_ item: CloudItem, to folder: String) async throws -> CloudItem {
    guard let path = try movedPath(item, into: folder) else { return item }
    return try await relocate(item, to: path, keepingOriginal: false)
  }

  func copy(_ item: CloudItem, to folder: String) async throws -> CloudItem {
    try await relocate(item, to: try copiedPath(item, into: folder), keepingOriginal: true)
  }

  /// Copies a blob, or every blob in a folder, and deletes the original once all of it is there. What was copied before
  /// something went wrong is deleted again.
  private func relocate(_ item: CloudItem, to path: String, keepingOriginal: Bool) async throws -> CloudItem {
    try await ensureFree(path, besides: item)
    guard item.isFolder else {
      try await copyBlob(item.path, to: path)
      if !keepingOriginal {
        do { try await delete(item) } catch {
          _ = try? await send("DELETE", path)
          throw error
        }
      }
      return await moved(item, to: path)
    }
    let prefix = item.path + "/"
    var names: [String] = []
    try await eachPage(under: prefix) { blobs in
      names += blobs.all("Blob").compactMap { $0.text("Name") }.filter { $0.hasPrefix(prefix) }
      if names.count > CloudWalk.most { throw CloudError.tooManyFiles(CloudWalk.most) }
      return true
    }
    // Other apps mark a folder with an empty blob of its own name.
    let marker = (try? await send("HEAD", item.path))?.http.value(forHTTPHeaderField: "x-ms-meta-hdi_isfolder") == "true"
    guard !names.isEmpty || marker else { throw CloudError.notFound(item.name) }
    let made = Guarded<[String]>([])
    do {
      if marker {
        try await copyBlob(item.path, to: path)
        made.withLock { $0.append(path) }
      }
      try await forEachConcurrently(names, atOnce: 8) { name in
        let destination = path + "/" + name.dropFirst(prefix.count)
        try await self.copyBlob(name, to: destination)
        made.withLock { $0.append(destination) }
      }
    } catch {
      let copies = made.withLock { $0 }
      // Deepest first: real folders, in accounts that have them, can only be deleted once they're empty.
      for copy in copies.sorted(by: { $0.count > $1.count }) { _ = try? await send("DELETE", copy) }
      throw error
    }
    if !keepingOriginal { try await delete(item) }
    return await moved(item, to: path)
  }

  /// Copies one blob within the account, never onto one that's there: Azure checks that as it makes the copy. Large ones can
  /// take a while, which is waited for, and the copy has to be as large as the original, or it's removed again.
  private func copyBlob(_ source: String, to destination: String) async throws {
    let original = endpoint + "/" + CloudPath.escape(container + "/" + source)
    let answer: HTTPClient.Response
    do {
      answer = try await send("PUT", destination, headers: ["x-ms-copy-source": original], body: Data(), isNew: true, attempts: 5)
    } catch CloudError.alreadyExists {
      // A copy whose answer got lost on the way was sent again, and found the first one there.
      let head = try await send("HEAD", destination)
      guard head.http.value(forHTTPHeaderField: "x-ms-copy-source") == original else { throw CloudError.alreadyExists(CloudPath.name(destination)) }
      return try await finishCopy(destination, of: source, status: head.http.value(forHTTPHeaderField: "x-ms-copy-status"), id: nil)
    }
    try await finishCopy(
      destination, of: source, status: answer.http.value(forHTTPHeaderField: "x-ms-copy-status"), id: answer.http.value(forHTTPHeaderField: "x-ms-copy-id"))
  }

  /// Waits while Azure copies, a little longer between looks each time, for up to ten minutes. A copy that's given up is
  /// stopped and removed, so that nothing half copied stays.
  private func finishCopy(_ destination: String, of source: String, status: String?, id: String?) async throws {
    let name = CloudPath.name(destination)
    var status = status ?? "success", id = id
    do {
      let clock = ContinuousClock(), start = clock.now
      var pause = 0.5
      while status == "pending" {
        guard clock.now - start < .seconds(600) else { throw CloudError.timedOut }
        try await Task.sleep(for: .seconds(pause))
        pause = min(pause * 2, 5)
        let head = try await send("HEAD", destination)
        status = head.http.value(forHTTPHeaderField: "x-ms-copy-status") ?? "success"
        id = id ?? head.http.value(forHTTPHeaderField: "x-ms-copy-id")
      }
      guard status == "success" else { throw CloudError.busy }
      let sizes = try await [source, destination].asyncMap { try await self.send("HEAD", $0).http.value(forHTTPHeaderField: "Content-Length") }
      guard sizes[0] == sizes[1] else { throw CloudError.damaged(name) }
    } catch {
      // Also when the person stopped it: a copy that goes on would be a surprise later.
      let stopping = Task.detached { [id] in
        if let id { _ = try? await self.send("PUT", destination, query: ["comp": "copy", "copyid": id], headers: ["x-ms-copy-action": "abort"], body: Data()) }
        _ = try? await self.send("DELETE", destination)
      }
      await stopping.value
      throw error
    }
  }

  // MARK: Links

  func shareLink(for item: CloudItem) async throws -> URL { try await shareLink(for: item, lasting: .day) }

  /// A shared access signature that lets anyone read the blob until it ends.
  func shareLink(for item: CloudItem, lasting lifetime: CloudLinkLifetime) async throws -> URL {
    guard !item.isFolder else { throw CloudError.unsupported }
    guard let key else { throw CloudError.invalidCredentials }
    _ = try await send("HEAD", item.path)
    let end = Date.now + min(lifetime.duration ?? 30 * 86_400, 30 * 86_400)
    return try Self.signedAddress(
      endpoint: endpoint, account: account, container: container, path: item.path, key: key, expires: end)
  }

  /// A service SAS for reading one blob, in the format of version 2020-12-06 and later.
  static func signedAddress(endpoint: String, account: String, container: String, path: String, key: Data, expires: Date) throws -> URL {
    let version = "2022-11-02", expiry = expires.formatted(Date.ISO8601FormatStyle())
    let protocols = endpoint.lowercased().hasPrefix("https:") ? "https" : "https,http"
    let resource = "/blob/\(account)/\(container)/\(path)"
    let toSign = ["r", "", expiry, resource, "", "", protocols, version, "b", "", "", "", "", "", "", ""].joined(separator: "\n")
    let signature = Data(HMAC<SHA256>.authenticationCode(for: Data(toSign.utf8), using: SymmetricKey(data: key))).base64EncodedString()
    let query = [("sv", version), ("sr", "b"), ("sp", "r"), ("se", expiry), ("spr", protocols), ("sig", signature)]
      .map { "\($0.0)=\(CloudPath.escape($0.1, keepingSlashes: false))" }.joined(separator: "&")
    guard let url = URL(string: endpoint + "/" + CloudPath.escape(container + "/" + path) + "?" + query) else { throw CloudError.invalidName }
    return url
  }

  // MARK: Searching

  /// Goes through the names below the folder, five thousand at a time, and keeps those whose last part has the text in it, and
  /// the folders on the way that do.
  func search(_ text: String, in folder: String) async throws -> [CloudItem] {
    guard let text = CloudSearch.query(text) else { return [] }
    let prefix = folder.isEmpty ? "" : folder + "/"
    let clock = ContinuousClock(), start = clock.now
    var found: [CloudItem] = [], folders = Set<String>(), pages = 0
    try await eachPage(under: prefix) { blobs in
      pages += 1
      for blob in blobs.all("Blob") {
        guard let name = blob.text("Name"), name.hasPrefix(prefix), name.count > prefix.count else { continue }
        let isMarker = blob.text("Metadata/hdi_isfolder") == "true" || name.hasSuffix("/")
        let parts = name.dropFirst(prefix.count).split(separator: "/", omittingEmptySubsequences: false)
        var path = folder
        for (index, part) in parts.enumerated() where !part.isEmpty {
          let part = String(part)
          guard CloudPath.isValidName(part) else { break }
          path = CloudPath.join(path, part)
          if index == parts.count - 1, !isMarker {
            if CloudSearch.matches(part, text) {
              found.append(
                CloudItem(
                  path: path, isFolder: false, size: blob.text("Properties/Content-Length").flatMap(Int64.init),
                  modified: blob.text("Properties/Last-Modified").flatMap(Self.listed)))
            }
          } else if folders.insert(path).inserted, CloudSearch.matches(part, text) {
            found.append(CloudItem(path: path, isFolder: true))
          }
        }
      }
      return found.count < CloudSearch.most && pages < CloudSearch.folders / 40 && clock.now - start < CloudSearch.time
    }
    return Array(found.prefix(CloudSearch.most))
  }

  /// Every blob whose name begins with `prefix`, page by page, as long as `each` wants more.
  private func eachPage(under prefix: String, _ each: (XMLElement) throws -> Bool) async throws {
    var marker: String?
    repeat {
      try Task.checkCancellation()
      var query = ["restype": "container", "comp": "list", "prefix": prefix, "include": "metadata"]
      query["marker"] = marker
      let answer = try await send("GET", "", query: query)
      guard let page = XMLElement.parse(answer.data) else { throw CloudError.busy }
      guard try each(page["Blobs"] ?? XMLElement(name: "Blobs")) else { return }
      marker = page.text("NextMarker").flatMap { $0.isEmpty ? nil : $0 }
    } while marker != nil
  }

  private static func listed(_ text: String) -> Date? {
    let formatter = DateFormatter()
    formatter.locale = Locale(identifier: "en_US_POSIX")
    formatter.timeZone = .gmt
    formatter.dateFormat = "EEE, dd MMM yyyy HH:mm:ss 'GMT'"
    return formatter.date(from: text)
  }
}

extension Array where Element: Sendable {
  /// One after another, in order.
  func asyncMap<T>(_ transform: (Element) async throws -> T) async rethrows -> [T] {
    var result: [T] = []
    result.reserveCapacity(count)
    for element in self { result.append(try await transform(element)) }
    return result
  }
}
