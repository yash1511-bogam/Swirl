import Foundation

/// What a program needs to go through the relay, for one kind of traffic. It holds the relay's password, so it's never logged
/// or saved, and its description leaves that out.
///
/// - yt-dlp: `environment` on a Mac and on Android, where other programs could read an argument; `ytdlpArguments` for yt-dlp
///   inside the app on iOS, which has no environment of its own.
/// - FFmpeg: `environment` (`http_proxy`, which it uses for HTTPS too). On a Mac, `sandboxAddress` is the only place its
///   sandbox lets it connect to (Scripts/media-tools/ffmpeg).
/// - curl, such as for FTP: `socksURL` as `CURLOPT_PROXY`.
/// - Players that only open an address: `playerURL(for:)`.
/// - macOS's ssh: `LocalRelay.ticket(for:to:port:)` and its `sshOptions`.
public struct RelayAccess: Sendable, Hashable, CustomStringConvertible, CustomDebugStringConvertible, CustomReflectable {
  public let kind: TrafficKind
  public let port: UInt16
  public let username: String
  public let password: String
  let playerToken: String

  /// `http://name:password@127.0.0.1:port`. The password has no characters that a URL would have to change.
  public var proxyURL: URL { URL(string: "http://\(username):\(password)@127.0.0.1:\(port)")! }

  /// The same as SOCKS5, with names looked up by the relay (`socks5h`).
  public var socksURL: URL { URL(string: "socks5h://\(username):\(password)@127.0.0.1:\(port)")! }

  /// What yt-dlp, FFmpeg and curl read. Addresses on this device go there directly, because they never leave it, except for an
  /// access that keeps to the internet: then they go through the relay too, which refuses them.
  public var environment: [String: String] {
    let proxy = proxyURL.absoluteString
    var values: [String: String] = [:]
    for name in ["http_proxy", "https_proxy", "all_proxy"] {
      values[name] = proxy
      values[name.uppercased()] = proxy
    }
    guard !keepsToTheInternet else { return values }
    values["no_proxy"] = "localhost,127.0.0.1,::1"
    values["NO_PROXY"] = values["no_proxy"]
    return values
  }

  /// Whether every connection through it has to reach the internet (`LocalRelay.access(for:keepingToTheInternet:)`).
  public var keepsToTheInternet: Bool { username.hasSuffix(LocalRelay.internetMark) }

  public var ytdlpArguments: [String] { ["--proxy", proxyURL.absoluteString] }

  /// What macOS's sandbox for the media tools may connect to: the relay, and nothing else.
  public var sandboxAddress: String { "localhost:\(port)" }

  /// The address a player opens instead of `url`. The relay loads it the way the route says, and rewrites playlists so
  /// that their parts come through it too. Nil for an address that isn't HTTP or HTTPS.
  public func playerURL(for url: URL) -> URL? { Self.playerURL(for: url, port: port, token: playerToken) }

  public var description: String { "relay \(username)@127.0.0.1:\(port)" }
  public var debugDescription: String { description }
  public var customMirror: Mirror { Mirror(self, children: ["kind": kind, "port": port], displayStyle: .struct) }

  /// `http://127.0.0.1:port/token/scheme/authority/path?query`. The path stays as it is, so that a player resolves what's
  /// relative in a playlist to the relay as well. Names and passwords in the address are left out, and so is the fragment,
  /// which never goes to a server anyway.
  static func playerURL(for url: URL, port: UInt16, token: String) -> URL? {
    let text = url.absoluteString
    guard let schemeEnd = text.range(of: "://") else { return nil }
    let scheme = text[..<schemeEnd.lowerBound].lowercased()
    guard scheme == "http" || scheme == "https", port != 0 else { return nil }
    var rest = text[schemeEnd.upperBound...]
    if let fragment = rest.firstIndex(of: "#") { rest = rest[..<fragment] }
    let cut = rest.firstIndex { $0 == "/" || $0 == "?" } ?? rest.endIndex
    var authority = String(rest[..<cut])
    if let at = authority.lastIndex(of: "@") { authority = String(authority[authority.index(after: at)...]) }
    guard !authority.isEmpty, LocalRelay.authority(LocalRelay.withPort(authority, scheme == "https" ? 443 : 80)) != nil else { return nil }
    let after = rest[cut...]
    let path = after.isEmpty ? "/" : after.hasPrefix("?") ? "/" + after : String(after)
    // The authority is one part of the path, so its brackets and colon are written as escapes.
    let part = authority.addingPercentEncoding(withAllowedCharacters: .alphanumerics.union(CharacterSet(charactersIn: ".-_"))) ?? authority
    return URL(string: "http://127.0.0.1:\(port)/\(token)/\(scheme)/\(part)\(path)")
  }
}

/// One connection through the relay to one place, for a program that can only send bytes, such as macOS's ssh. It's good for
/// one use within two minutes.
public struct RelayTicket: Sendable, CustomStringConvertible {
  public let port: UInt16
  let token: String

  /// The variable that has the ticket in it: programs see the environment of who started them, and others can't read it.
  public static let variable = "SWIRL_RELAY_TICKET"

  public var environment: [String: String] { [Self.variable: token] }

  /// For ssh. ssh runs a ProxyCommand as `exec` and the command, in `/bin/sh`, so it has to be one program: a shell of its own,
  /// which writes the ticket and then hands the bytes on through macOS's `nc`. ssh reads `%%` as `%`, and the ticket never is
  /// in a command line, where other users could see it.
  public var sshOptions: [String] { ["-o", "ProxyCommand=\(proxyCommand)"] }

  var proxyCommand: String {
    "/bin/sh -c '{ printf \"SWIRL %%s\\r\\n\" \"$\(Self.variable)\"; exec /bin/cat; } | exec /usr/bin/nc 127.0.0.1 \(port)'"
  }

  public var description: String { "relay ticket for 127.0.0.1:\(port)" }
}
