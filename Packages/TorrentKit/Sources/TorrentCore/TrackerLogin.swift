import Foundation

/// Trackers whose address has a name and password in it, such as `https://name:secret@tracker.example/announce`. The login
/// only ever goes to the tracker itself: what's shown, copied, shared, exported or written to a log is the address without it.
extension TrackerURL {
  /// The address without its login, or the address itself if it has none.
  public static func withoutLogin(_ address: String) -> String {
    guard let parts = parts(of: address), let at = parts.authority.lastIndex(of: "@") else { return address }
    return String(address[..<parts.authority.startIndex]) + String(address[address.index(after: at)...])
  }

  /// Whether the address has a name or a password in it.
  public static func hasLogin(_ address: String) -> Bool { parts(of: address)?.authority.contains("@") == true }

  /// The name and password in the address, decoded. Nil when it has none.
  public static func login(_ address: String) -> (name: String, password: String)? {
    guard let parts = parts(of: address), let at = parts.authority.lastIndex(of: "@") else { return nil }
    let userinfo = parts.authority[..<at]
    let colon = userinfo.firstIndex(of: ":")
    let name = String(userinfo[..<(colon ?? userinfo.endIndex)])
    let password = colon.map { String(userinfo[userinfo.index(after: $0)...]) } ?? ""
    return (name.removingPercentEncoding ?? name, password.removingPercentEncoding ?? password)
  }

  /// The address with this login instead of its own, or without any.
  public static func with(login: (name: String, password: String)?, _ address: String) -> String {
    let plain = withoutLogin(address)
    guard let login, !login.name.isEmpty || !login.password.isEmpty, let parts = parts(of: plain) else { return plain }
    let name = login.name.addingPercentEncoding(withAllowedCharacters: .urlUserAllowed) ?? ""
    let password = login.password.addingPercentEncoding(withAllowedCharacters: .urlPasswordAllowed) ?? ""
    let userinfo = password.isEmpty ? name : name + ":" + password
    return String(plain[..<parts.authority.startIndex]) + userinfo + "@" + String(plain[parts.authority.startIndex...])
  }

  /// What one tracker's addresses have in common, also when one has a login and the other doesn't: the address without its
  /// login, with the scheme and host in small letters.
  public static func identity(_ address: String) -> String {
    let plain = withoutLogin(address.trimmingCharacters(in: .whitespacesAndNewlines))
    guard let parts = parts(of: plain) else { return plain }
    return plain[..<parts.authority.endIndex].lowercased() + plain[parts.authority.endIndex...]
  }

  /// The scheme, and what comes between "://" and the path, the query or the fragment.
  private static func parts(of address: String) -> (scheme: Substring, authority: Substring)? {
    guard let separator = address.range(of: "://") else { return nil }
    let rest = address[separator.upperBound...]
    let end = rest.firstIndex { $0 == "/" || $0 == "?" || $0 == "#" } ?? rest.endIndex
    return (address[..<separator.lowerBound], rest[..<end])
  }
}
