import Foundation

/// Renaming, moving and copying at the service, links and searching. S3 can't rename: a file gets another name by being
/// copied to it at the service and deleted where it was. A folder is everything whose name begins with it.
extension S3Drive {
  var capabilities: CloudCapabilities { [.rename, .move, .copy, .share, .search] }
  /// A signed address lasts a week at most.
  var linkLifetimes: [CloudLinkLifetime] { [.day, .hour, .week] }

  /// S3 copies at most 5 GB at once. Larger files are copied in parts, also at the service.
  static let largestCopy: Int64 = 5 * 1024 * 1024 * 1024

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

  /// Copies a file, or everything in a folder, and deletes the original once all of it is there. What was copied before
  /// something went wrong is deleted again, so that nothing is left there twice.
  private func relocate(_ item: CloudItem, to path: String, keepingOriginal: Bool) async throws -> CloudItem {
    try await ensureFree(path, besides: item)
    guard item.isFolder else {
      let current = try await size(of: item.path) ?? item.size
      try await copyObject(item.path, to: path, size: current)
      if !keepingOriginal {
        do { try await delete(item) } catch {
          try? await delete(CloudItem(path: path, isFolder: false))
          throw error
        }
      }
      return await moved(item, to: path)
    }
    let prefix = item.path + "/", target = path + "/"
    var files: [(key: String, size: Int64?)] = []
    try await eachPage(under: prefix) { page in
      for entry in page.all("Contents") {
        guard let key = entry.text("Key"), key.hasPrefix(prefix) else { continue }
        files.append((key, entry.text("Size").flatMap(Int64.init)))
      }
      if files.count > CloudWalk.most { throw CloudError.tooManyFiles(CloudWalk.most) }
      return true
    }
    guard !files.isEmpty else { throw CloudError.notFound(item.name) }
    let made = Guarded<[String]>([])
    do {
      try await forEachConcurrently(files, atOnce: 8) { file in
        let destination = target + file.key.dropFirst(prefix.count)
        try await self.copyObject(file.key, to: destination, size: file.size)
        made.withLock { $0.append(destination) }
      }
    } catch {
      let copies = made.withLock { $0 }
      try? await forEachConcurrently(copies) { try await self.delete(CloudItem(path: $0, isFolder: false)) }
      throw error
    }
    // Only once everything is there. If deleting fails on the way, both stay, and nothing is lost.
    if !keepingOriginal { try await delete(item) }
    return await moved(item, to: path)
  }

  /// How large a file is now, as HEAD says.
  private func size(of key: String) async throws -> Int64? {
    try await send("HEAD", key: key).http.value(forHTTPHeaderField: "Content-Length").flatMap(Int64.init)
  }

  private func copySource(_ key: String) -> String { CloudPath.escape(bucket + "/" + key) }

  /// Copies one file at the service, never onto one that's there: with the service's condition where it has one for copies,
  /// and otherwise after looking just before. The copy has to be as large as the original, or it's removed again.
  private func copyObject(_ source: String, to destination: String, size: Int64?) async throws {
    let flavor = currentFlavor
    // Google copies any size at once, and has no copies in parts.
    if let size, size > Self.largestCopy, !flavor.hasGoogleHash { return try await copyInParts(source, to: destination, size: size) }
    let headers = [flavor.hasGoogleHash ? "x-goog-copy-source" : "x-amz-copy-source": copySource(source)]
    let condition = flavor.hasCondition ? ["if-none-match": "*"] : flavor.hasGenerationMatch ? ["x-goog-if-generation-match": "0"] : [:]
    for attempt in 1...3 {
      let answer: HTTPClient.Response
      let refused = Flag()
      do {
        answer = try await send("PUT", key: destination, headers: headers.merging(condition) { $1 }, refused: condition.isEmpty ? nil : refused)
      } catch where refused.isSet {
        // This service has no condition for copies. It was looked at just before.
        try await ensureFree(destination)
        answer = try await send("PUT", key: destination, headers: headers)
      } catch CloudError.alreadyExists {
        // A copy whose answer got lost on the way was sent again, and found the first one there.
        guard try await isSame(source, destination) else { throw CloudError.alreadyExists(CloudPath.name(destination)) }
        return
      }
      // S3 can answer "OK" and report a problem inside the answer. Nothing was copied then.
      if let reply = XMLElement.parse(answer.data), reply.name == "Error" {
        let problem = self.problem(reply, status: 500, http: answer.http, key: destination)
        if problem.isTemporary, attempt < 3 {
          try await Task.sleep(for: .seconds(attempt))
          continue
        }
        throw problem
      }
      return try await checkCopy(destination, size: size)
    }
    throw CloudError.busy
  }

  /// Whether a file has the original's size and ETag, which a copy at the service keeps for files that went in one go.
  private func isSame(_ source: String, _ destination: String) async throws -> Bool {
    let original = try await send("HEAD", key: source).http, copy = try await send("HEAD", key: destination).http
    let tags = [original, copy].map { $0.value(forHTTPHeaderField: "ETag").map(Self.normalized) }
    let sizes = [original, copy].map { $0.value(forHTTPHeaderField: "Content-Length") }
    return tags[0] != nil && tags[0] == tags[1] && sizes[0] == sizes[1]
  }

  private func checkCopy(_ destination: String, size: Int64?) async throws {
    guard let size else { return }
    let stated: Int64?
    do { stated = try await self.size(of: destination) } catch CloudError.notFound { throw CloudError.damaged(CloudPath.name(destination)) }
    guard let stated, stated != size else { return }
    try? await delete(CloudItem(path: destination, isFolder: false))
    throw CloudError.damaged(CloudPath.name(destination))
  }

  /// Copies a file larger than S3 copies at once in parts, at the service. The upload is noted, so that it's found and
  /// removed if the app quits in the middle (`UploadLedger`).
  private func copyInParts(_ source: String, to destination: String, size: Int64) async throws {
    let start = try await send("POST", key: destination, query: ["uploads": ""], body: Data())
    guard let id = XMLElement.parse(start.data)?.text("UploadId") else { throw CloudError.busy }
    UploadLedger.shared.opened(.init(owner: owner, kind: .s3), token: id, path: destination)
    let partSize = Self.partSize(for: size, smallest: 512 * 1_048_576, atMost: 10_000)
    let count = Int((size + partSize - 1) / partSize)
    let tags = Guarded<[Int: String]>([:])
    do {
      try await forEachConcurrently(Array(0..<count), atOnce: 4) { index in
        let from = Int64(index) * partSize, to = min(from + partSize, size) - 1
        let tag = try await self.copyPart(source, to: destination, upload: id, number: index + 1, bytes: from...to)
        tags.withLock { $0[index] = tag }
      }
      let known = tags.withLock { $0 }
      let list = try (0..<count).map { index in
        guard let tag = known[index] else { throw CloudError.busy }
        return "<Part><PartNumber>\(index + 1)</PartNumber><ETag>\(Self.xmlEscaped(tag))</ETag></Part>"
      }.joined()
      let body = Data("<CompleteMultipartUpload>\(list)</CompleteMultipartUpload>".utf8)
      let condition = currentFlavor.hasCondition ? ["if-none-match": "*"] : [:]
      let refused = Flag()
      let done: HTTPClient.Response
      do {
        done = try await send("POST", key: destination, query: ["uploadId": id], headers: condition, body: body, attempts: 5, refused: condition.isEmpty ? nil : refused)
      } catch where refused.isSet {
        try await ensureFree(destination)
        done = try await send("POST", key: destination, query: ["uploadId": id], body: body, attempts: 5)
      }
      if let reply = XMLElement.parse(done.data), reply.name == "Error" { throw problem(reply, status: 500, http: done.http, key: destination) }
      UploadLedger.shared.closed(id)
    } catch {
      // Parts that were copied would be stored, and charged for, until they're removed.
      _ = try? await send("DELETE", key: destination, query: ["uploadId": id], attempts: 1)
      UploadLedger.shared.closed(id)
      throw error
    }
    try await checkCopy(destination, size: size)
  }

  private func copyPart(_ source: String, to destination: String, upload: String, number: Int, bytes: ClosedRange<Int64>) async throws -> String {
    let headers = ["x-amz-copy-source": copySource(source), "x-amz-copy-source-range": "bytes=\(bytes.lowerBound)-\(bytes.upperBound)"]
    for attempt in 1...3 {
      let answer = try await send("PUT", key: destination, query: ["partNumber": "\(number)", "uploadId": upload], headers: headers, attempts: 5)
      let reply = XMLElement.parse(answer.data)
      if let reply, reply.name == "Error" {
        let problem = self.problem(reply, status: 500, http: answer.http, key: destination)
        if problem.isTemporary, attempt < 3 {
          try await Task.sleep(for: .seconds(attempt))
          continue
        }
        throw problem
      }
      guard let tag = reply?.text("ETag") ?? answer.http.value(forHTTPHeaderField: "ETag") else { throw CloudError.busy }
      return tag
    }
    throw CloudError.busy
  }

  // MARK: Links

  func shareLink(for item: CloudItem) async throws -> URL { try await shareLink(for: item, lasting: .day) }

  /// A signed address that lets anyone read the file until it ends. S3 can't take it back before, except by deleting the key.
  func shareLink(for item: CloudItem, lasting lifetime: CloudLinkLifetime) async throws -> URL {
    guard !item.isFolder else { throw CloudError.unsupported }
    // A link to nothing would only disappoint whoever gets it.
    _ = try await send("HEAD", key: item.path)
    let endpoint = try await self.endpoint.find()
    let request = try S3Signer(keyID: keyID, secret: secret, region: endpoint.region)
      .presigned("GET", endpoint: endpoint.url, path: bucket + "/" + item.path, lifetime: min(lifetime.duration ?? 604_800, 604_800))
    guard let url = request.url else { throw CloudError.invalidName }
    return url
  }

  // MARK: Searching

  /// Goes through the names below the folder, a thousand at a time, and keeps those whose last part has the text in it, and the
  /// folders on the way that do.
  func search(_ text: String, in folder: String) async throws -> [CloudItem] {
    guard let text = CloudSearch.query(text) else { return [] }
    let prefix = folder.isEmpty ? "" : folder + "/"
    let clock = ContinuousClock(), start = clock.now
    var found: [CloudItem] = [], folders = Set<String>(), pages = 0
    try await eachPage(under: prefix) { page in
      pages += 1
      for entry in page.all("Contents") {
        guard let key = entry.text("Key"), key.hasPrefix(prefix), key.count > prefix.count else { continue }
        let parts = key.dropFirst(prefix.count).split(separator: "/", omittingEmptySubsequences: false)
        var path = folder
        for (index, part) in parts.enumerated() where !part.isEmpty {
          let name = String(part)
          guard CloudPath.isValidName(name) else { break }
          path = CloudPath.join(path, name)
          if index == parts.count - 1 {
            if CloudSearch.matches(name, text) {
              found.append(
                CloudItem(path: path, isFolder: false, size: entry.text("Size").flatMap(Int64.init), modified: entry.text("LastModified").flatMap(Self.listed)))
            }
          } else if folders.insert(path).inserted, CloudSearch.matches(name, text) {
            found.append(CloudItem(path: path, isFolder: true))
          }
        }
      }
      return found.count < CloudSearch.most && pages < CloudSearch.folders / 10 && clock.now - start < CloudSearch.time
    }
    return Array(found.prefix(CloudSearch.most))
  }

  /// Every name that begins with `prefix`, a thousand at a time, as long as `each` wants more.
  private func eachPage(under prefix: String, _ each: (XMLElement) throws -> Bool) async throws {
    var token: String?
    repeat {
      try Task.checkCancellation()
      var query = ["list-type": "2", "prefix": prefix]
      query["continuation-token"] = token
      let answer = try await send("GET", key: "", query: query)
      guard let page = XMLElement.parse(answer.data) else { throw CloudError.busy }
      guard try each(page) else { return }
      token = page.text("IsTruncated") == "true" ? page.text("NextContinuationToken") : nil
    } while token != nil
  }

  private static func listed(_ text: String) -> Date? {
    try? Date(text, strategy: Date.ISO8601FormatStyle(includingFractionalSeconds: text.contains(".")))
  }

  private static func xmlEscaped(_ text: String) -> String {
    text.replacingOccurrences(of: "&", with: "&amp;").replacingOccurrences(of: "<", with: "&lt;").replacingOccurrences(of: ">", with: "&gt;")
  }
}
