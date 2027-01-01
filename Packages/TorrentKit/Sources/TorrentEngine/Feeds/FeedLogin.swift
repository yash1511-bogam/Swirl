import Foundation

/// A feed's login: a user name and password (HTTP Basic), or the cookie some sites want instead. The app only ever keeps it
/// in its encrypted store, and only sends it to the feed's own site.
public struct FeedLogin: Codable, Hashable, Sendable {
  public var username = ""
  public var password = ""
  /// Such as "uid=…; pass=…".
  public var cookie = ""

  public init(username: String = "", password: String = "", cookie: String = "") {
    self.username = username
    self.password = password
    self.cookie = cookie
  }

  public var isEmpty: Bool { username.isEmpty && password.isEmpty && cookie.isEmpty }

  public var headers: [String: String] {
    var headers: [String: String] = [:]
    if !username.isEmpty || !password.isEmpty { headers["Authorization"] = "Basic " + Data("\(username):\(password)".utf8).base64EncodedString() }
    if !cookie.isEmpty { headers["Cookie"] = cookie }
    return headers
  }

  /// A login made from what a person typed, or why it can't be one. Nothing in it can change the request it goes with.
  public static func checked(username: String, password: String, cookie: String) throws(FeedLoginProblem) -> FeedLogin {
    let name = username.trimmingCharacters(in: .whitespacesAndNewlines), cookie = cookie.trimmingCharacters(in: .whitespacesAndNewlines)
    guard !name.contains(":") else { throw .colonInName }
    guard name.utf8.count <= 512, password.utf8.count <= 1_024, cookie.utf8.count <= 4_096 else { throw .tooLong }
    guard cookie.unicodeScalars.allSatisfy({ (0x20...0x7E).contains($0.value) }) else { throw .unusableCookie }
    guard !(name + password).unicodeScalars.contains(where: { $0.value < 0x20 || $0.value == 0x7F }) else { throw .unusableText }
    return FeedLogin(username: name, password: password, cookie: cookie)
  }

  /// Logins only go over HTTPS, or to a server in the same home.
  public static func maySend(to url: URL) -> Bool { url.scheme?.lowercased() == "https" || !TrackerURL.isPublic(url.absoluteString) }

  /// Whether a login for a feed at `feed` goes along to `url`: its own site, also a part of it with another name, such as a
  /// torrent file on "dl.example.org" for a feed on "example.org". Never anywhere else.
  public static func belongs(_ url: URL, toFeedAt feed: URL) -> Bool {
    guard maySend(to: url), let host = url.host?.lowercased(), let feedHost = feed.host?.lowercased(), !host.isEmpty, !feedHost.isEmpty else { return false }
    return host == feedHost || host.hasSuffix("." + feedHost) || feedHost.hasSuffix("." + host)
  }
}

public enum FeedLoginProblem: Error, Sendable, Hashable, LocalizedError {
  case colonInName
  case unusableCookie
  case unusableText
  case tooLong

  public var errorDescription: String? {
    switch self {
    case .colonInName: String(localized: "A user name for a feed can’t contain a colon.")
    case .unusableCookie: String(localized: "A cookie can only have letters, digits and punctuation, on one line.")
    case .unusableText: String(localized: "A login can’t contain line breaks or other invisible characters.")
    case .tooLong: String(localized: "That’s too long for a login.")
    }
  }
}
