import Foundation

extension WebDAVDrive {
  /// Finds out what the server is. Nextcloud and ownCloud are recognized by their own addresses, or by what they say about
  /// themselves at the address that was entered, so that the server's address is enough for them. Everything else is
  /// WebDAV at the address as it was entered. Either way the top folder has to be there.
  func discover() async throws -> Layout {
    let address = try self.address.get()
    var layout = Layout(root: address.url)
    let encoded = address.url.path(percentEncoded: true).split(separator: "/").map(String.init)
    let names = encoded.map { $0.removingPercentEncoding ?? $0 }
    if let at = names.firstIndex(of: "remote.php") {
      let base = Self.prefix(of: address.url, segments: encoded.prefix(at))
      let rest = Array(names[(at + 1)...])
      if rest.count >= 3, rest[0] == "dav", rest[1] == "files" {
        layout.cloud = try await cloud(at: base, user: rest[2], folder: rest.dropFirst(3).joined(separator: "/"))
      } else if rest.first == "webdav" || rest == ["dav"] {
        // The older address, which has no user in it.
        layout.cloud = try await cloud(at: base, user: nil, folder: rest.first == "webdav" ? rest.dropFirst().joined(separator: "/") : "")
      }
    } else if let status = try await status(at: address.url) {
      layout.cloud = try await cloud(at: address.url, user: nil, folder: "", status: status)
    }
    if let cloud = layout.cloud {
      layout.root = Layout.url(cloud.base, ["remote.php/dav/files", cloud.user, cloud.folder].filter { !$0.isEmpty }.joined(separator: "/"), isFolder: true)
    }
    // The top folder is there and is one: otherwise the address isn't right.
    let answer: HTTPClient.Response
    do {
      answer = try await send(
        "PROPFIND", layout.root, name: "", headers: ["Depth": "0", "Content-Type": Self.xml], body: Self.listing, accepting: [207])
    } catch CloudError.notFound {
      throw CloudError.notWebDAV
    }
    guard answer.http.statusCode == 207, let first = DAVXML.multistatus(answer.data)?.first,
      first.properties[.dav("resourcetype")]?.children.contains(.dav("collection")) == true
    else { throw CloudError.notWebDAV }
    return layout
  }

  /// What Nextcloud and ownCloud say about themselves where they're installed, without signing in. Nil for other servers.
  private func status(at base: URL) async throws -> (product: String, isNextcloud: Bool)? {
    let answer: HTTPClient.Response
    do {
      answer = try await send("GET", Layout.url(base, "status.php", isFolder: false), name: "", limit: 65_536, signed: false)
    } catch let error as CloudError where !error.isTemporary && error != .untrustedCertificate && !Self.isTrustProblem(error) {
      // Anything else than the server itself not answering means that it isn't one of them.
      return nil
    }
    guard let json = answer.data.json, json["installed"] as? Bool == true, json["version"] is String else { return nil }
    // Nextcloud's name can be changed by whoever runs it. ownCloud says that it's ownCloud.
    let product = (json["productname"] as? String).map(Self.shown) ?? ""
    return (product, !product.lowercased().contains("owncloud"))
  }

  private static func isTrustProblem(_ error: CloudError) -> Bool {
    switch error {
    case .unknownServer, .serverChanged: true
    default: false
    }
  }

  /// Where Nextcloud's or ownCloud's own interfaces are, and what they offer.
  private func cloud(at base: URL, user: String?, folder: String, status known: (product: String, isNextcloud: Bool)? = nil) async throws -> Layout.Cloud {
    var status = known
    if status == nil { status = try await self.status(at: base) }
    let named: String
    if let user { named = user } else { named = try await principal(at: base) }
    guard CloudPath.isValidName(named) else { throw CloudError.notWebDAV }
    var cloud = Layout.Cloud(base: base, user: named, isNextcloud: status?.isNextcloud ?? true, folder: folder)
    var found: HTTPClient.Response?
    do {
      found = try await send(
        "GET", Layout.url(base, "ocs/v2.php/cloud/capabilities", isFolder: false).appending(queryItems: [.init(name: "format", value: "json")]),
        name: "", headers: ["OCS-APIRequest": "true", "Accept": "application/json"], limit: 1 << 20)
    } catch let error as CloudError {
      // Without them, files go in one request. A wrong password or a server that's away is a problem of its own.
      switch error {
      case .notFound, .accessDenied, .notWebDAV, .server: found = nil
      default: throw error
      }
    }
    let data = (found?.data.json?["ocs"] as? [String: Any])?["data"] as? [String: Any]
    let capabilities = data?["capabilities"] as? [String: Any]
    // Both of them say "1.0" here. Their uploads in parts work alike.
    if let chunking = (capabilities?["dav"] as? [String: Any])?["chunking"] as? String, !chunking.isEmpty {
      cloud.uploads = Layout.url(base, "remote.php/dav/uploads/" + named, isFolder: true)
    }
    let files = capabilities?["files"] as? [String: Any], chunked = files?["chunked_upload"] as? [String: Any]
    cloud.largestPart = (chunked?["max_size"] as? NSNumber)?.int64Value
    cloud.atOnce = (chunked?["max_parallel_count"] as? NSNumber)?.intValue
    cloud.hasTrash = (files?["undelete"] as? Bool) == true
    // A server that makes every public link end after so many days takes none that lasts longer.
    let expiry = ((capabilities?["files_sharing"] as? [String: Any])?["public"] as? [String: Any])?["expire_date"] as? [String: Any]
    if (expiry?["enforced"] as? Bool) == true, let days = (expiry?["days"] as? NSNumber)?.intValue ?? (expiry?["days"] as? String).flatMap({ Int($0) }) {
      cloud.mostLinkDays = min(max(days, 1), 36_500)
    }
    return cloud
  }

  /// The user's identifier in the server's paths, which it says when it's asked who signed in.
  private func principal(at base: URL) async throws -> String {
    let answer = try await send(
      "PROPFIND", Layout.url(base, "remote.php/dav", isFolder: true), name: "", headers: ["Depth": "0", "Content-Type": Self.xml], body: Self.principal,
      accepting: [207])
    guard answer.http.statusCode == 207, let href = DAVXML.multistatus(answer.data)?.first?.properties[.dav("current-user-principal")]?.hrefs.first,
      let names = Self.segments(ofHref: href), let user = names.last, names.count >= 2, names[names.count - 2] == "users"
    else { throw CloudError.invalidCredentials }
    return user
  }

  /// The same server with only the first of its path's names, ending with "/".
  private static func prefix(of url: URL, segments: ArraySlice<String>) -> URL {
    guard var parts = URLComponents(url: url, resolvingAgainstBaseURL: false) else { return url }
    parts.percentEncodedPath = "/" + segments.joined(separator: "/") + (segments.isEmpty ? "" : "/")
    return parts.url ?? url
  }
}

// MARK: Unfinished uploads

/// Nextcloud and ownCloud keep the parts of an upload that was never put together for a day after its last part arrived.
/// Swirl lists them and can remove them before.
extension WebDAVDrive: TidyingDrive {
  /// How long Nextcloud keeps an upload in parts after its last part arrived.
  static let uploadsKept: TimeInterval = 24 * 3600

  func listUnfinished() async throws -> UnfinishedUpload.Found {
    let layout = try await layout()
    guard let uploads = layout.cloud?.uploads else { return .init(uploads: [], isComplete: true) }
    let answer: HTTPClient.Response
    do {
      answer = try await send("PROPFIND", uploads, name: "", headers: ["Depth": "1", "Content-Type": Self.xml], body: Self.listing, accepting: [207])
    } catch CloudError.notFound {
      return .init(uploads: [], isComplete: true)
    }
    guard answer.http.statusCode == 207, let responses = DAVXML.multistatus(answer.data) else { throw Self.unreadable }
    let notes = UploadLedger.shared.entries(of: owner)
    var found: [UnfinishedUpload] = []
    for item in Self.items(responses, in: "", at: uploads).prefix(UnfinishedUpload.most) where item.isFolder {
      let token = uploads.absoluteString + CloudPath.escape(item.name, keepingSlashes: false)
      guard UnfinishedUpload.isUsable(token) else { continue }
      let path = notes.first { $0.token == token }?.path ?? item.name
      found.append(
        UnfinishedUpload(
          kind: .webdav, token: token, path: path, started: nil, stored: nil, expires: item.modified.map { $0 + Self.uploadsKept }))
    }
    return .init(uploads: found, isComplete: responses.count <= UnfinishedUpload.most)
  }

  func discard(_ upload: UnfinishedUpload) async throws {
    let layout = try await layout()
    // Only folders of uploads at this server are ever removed this way.
    guard let uploads = layout.cloud?.uploads, upload.token.hasPrefix(uploads.absoluteString), let url = URL(string: upload.token + "/") else {
      throw CloudError.notFound(upload.name)
    }
    try await send("DELETE", url, name: upload.name)
  }
}
