import Foundation

/// Takes out what signs in before anything leaves the server, so that no answer, state or event ever carries a password, even
/// one that a later setting or error might contain.
public enum Redaction {
  /// Parts of member names that stand for something secret, in lower case and without separators.
  static let words = [
    "password", "passphrase", "passwd", "secret", "credential", "privatekey", "apikey", "accesskey", "accesstoken", "refreshtoken",
    "sessiontoken", "authorization", "cookie", "bearer",
  ]

  public static func scrub(_ value: JSONValue) -> JSONValue {
    switch value {
    case .object(let members):
      var kept: [String: JSONValue] = [:]
      for (name, member) in members {
        // A flag such as `ssh.jump.hasPassword` only says whether a secret is saved, which the apps show, so it stays. Every
        // other value named like a secret goes, whatever its kind.
        if case .bool = member {
          kept[name] = member
        } else if !isSecret(name) {
          kept[name] = scrub(member)
        }
      }
      return .object(kept)
    case .array(let items): return .array(items.map(scrub))
    case .string(let text): return .string(withoutPassword(text))
    default: return value
    }
  }

  static func isSecret(_ name: String) -> Bool {
    let plain = name.lowercased().filter { $0.isLetter || $0.isNumber }
    return words.contains { plain.contains($0) }
  }

  /// Addresses such as "ftp://anna:secret@nas/" without the password: "ftp://anna@nas/", every one in the text, not only the first.
  public static func withoutPassword(_ text: String) -> String {
    var result = ""
    var rest = text[...]
    while let scheme = rest.range(of: "://") {
      let after = rest[scheme.upperBound...]
      let authority = after[..<(after.firstIndex { $0 == "/" || $0 == "?" || $0 == "#" } ?? after.endIndex)]
      result += rest[..<scheme.upperBound]
      if let at = authority.lastIndex(of: "@"), let colon = authority[..<at].firstIndex(of: ":") {
        result += authority[..<colon]
        rest = after[at...]
      } else {
        // What follows can hold the next address, also inside this one's authority.
        rest = after
      }
    }
    return result + rest
  }
}
