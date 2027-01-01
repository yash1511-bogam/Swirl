import Foundation
import Synchronization

#if canImport(FoundationNetworking)
import FoundationNetworking
#endif

/// Servers that said they also answer over HTTP/3 (RFC 9114), in their `Alt-Svc` field (RFC 7838).
///
/// The system learns that by itself too, but only for the session that heard it, and every connection of a download has a
/// session of its own. So what one answer says is kept here, and the next connections to that server ask for HTTP/3 from
/// their first request on (`URLRequest.assumesHTTP3Capable`); the system falls back to HTTP/2 or 1.1 where QUIC doesn't get
/// through. It's only asked for where the system has HTTP/3, which FoundationNetworking on Android and Linux hasn't, and
/// where the route lets QUIC's UDP go straight to the server (`DownloadNetwork.allowsHTTP3(to:)`).
final class HTTP3Servers: Sendable {
  static let shared = HTTP3Servers()
  /// More would be servers nobody loads from again.
  static let limit = 512
  /// What RFC 7838 assumes when the field doesn't say, and the longest that's believed, whatever it says.
  static let usual: TimeInterval = 86_400, longest: TimeInterval = 7 * 86_400

  private let known = Mutex<[WebOrigin: Date]>([:])

  /// How many servers are known now.
  var count: Int { known.withLock { $0.count } }

  /// Takes what an answer from `url` said in its `Alt-Svc` field, which replaces whatever that server said before. An answer
  /// without the field changes nothing.
  func note(_ field: String?, from url: URL, now: Date = Date()) {
    guard let field, let origin = WebOrigin(url), origin.scheme == "https" else { return }
    let lifetime = Self.http3(in: field, for: origin)
    known.withLock { known in
      guard let lifetime, lifetime > 0 else {
        known[origin] = nil
        return
      }
      known[origin] = now.addingTimeInterval(min(lifetime, Self.longest))
      guard known.count > Self.limit else { return }
      // Those that end first go first.
      for (old, _) in known.sorted(by: { $0.value < $1.value }).prefix(known.count - Self.limit) { known[old] = nil }
    }
  }

  /// Whether `url`'s server said it has HTTP/3, and that still holds.
  func has(_ url: URL, now: Date = Date()) -> Bool {
    guard let origin = WebOrigin(url), origin.scheme == "https" else { return false }
    return known.withLock { known in
      guard let until = known[origin] else { return false }
      if until > now { return true }
      known[origin] = nil
      return false
    }
  }

  /// Asks for HTTP/3 in `request` where `url`'s server has it and `network` lets QUIC go to `host`.
  func prepare(_ request: inout URLRequest, for url: URL, host: String, network: any DownloadNetwork) {
    guard has(url), network.allowsHTTP3(to: host) else { return }
    #if canImport(Darwin)
    request.assumesHTTP3Capable = true
    #endif
  }

  /// For how many seconds an `Alt-Svc` field says that `origin` answers over HTTP/3 at the same port, or nil if it doesn't
  /// say so, or says "clear". Another host or port is left out: that's not where the system goes when asked for HTTP/3.
  static func http3(in field: String, for origin: WebOrigin) -> TimeInterval? {
    let field = field.trimmingCharacters(in: .whitespaces)
    guard field != "clear", field.utf8.count <= 1_024 else { return nil }
    for entry in split(field, at: ",").prefix(16) {
      let parts = split(entry, at: ";")
      guard let first = parts.first, let equals = first.firstIndex(of: "=") else { continue }
      let name = first[..<equals].trimmingCharacters(in: .whitespaces)
      let quoted = first[first.index(after: equals)...].trimmingCharacters(in: .whitespaces)
      guard name == "h3", quoted.count >= 3, quoted.hasPrefix("\""), quoted.hasSuffix("\""), !quoted.contains("\\") else { continue }
      let authority = quoted.dropFirst().dropLast()
      guard let colon = authority.lastIndex(of: ":"), let port = Int(authority[authority.index(after: colon)...]), (1...65_535).contains(port)
      else { continue }
      let host = String(authority[..<colon])
      guard host.isEmpty ? port == origin.port : origin.matches(host: host, port: port, scheme: nil) else { continue }
      var lifetime = usual
      for parameter in parts.dropFirst() {
        let pair = parameter.split(separator: "=", maxSplits: 1).map { $0.trimmingCharacters(in: .whitespaces) }
        guard pair.count == 2, pair[0].lowercased() == "ma" else { continue }
        let value = pair[1].trimmingCharacters(in: CharacterSet(charactersIn: "\""))
        guard value.count <= 12, let seconds = Int(value), seconds >= 0 else { return nil }
        lifetime = TimeInterval(seconds)
      }
      return lifetime
    }
    return nil
  }

  /// `text` cut at `separator` where that isn't inside quotes.
  private static func split<Text: StringProtocol>(_ text: Text, at separator: Character) -> [Text.SubSequence] {
    var parts: [Text.SubSequence] = []
    var start = text.startIndex, isQuoted = false
    for index in text.indices {
      let character = text[index]
      if character == "\"" {
        isQuoted.toggle()
      } else if character == separator, !isQuoted {
        parts.append(text[start..<index])
        start = text.index(after: index)
      }
    }
    parts.append(text[start...])
    return parts
  }
}

/// The protocol a connection used, in the words DownloadKit keeps: "h3", "h2" or "http/1.1".
enum HTTPVersion {
  /// From what the system's metrics say (`URLSessionTaskTransactionMetrics.networkProtocolName`).
  static func name(_ system: String?) -> String? {
    guard let name = system?.trimmingCharacters(in: .whitespaces).lowercased(), !name.isEmpty, name.utf8.count <= 32 else { return nil }
    // Drafts of HTTP/3 went by names such as "h3-29".
    return name.hasPrefix("h3") ? "h3" : name
  }
}
