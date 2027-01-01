#if os(Android) || os(Linux)
import Crypto
#else
import CryptoKit
#endif
import Foundation

/// What a server's QR code holds: where it is, the SHA-256 of its public key, and a secret that works once.
///
/// It's a link, `swirl://pair?v=1&k=…&s=…&a=192.168.1.5%3A7443&n=Mac%20mini&e=1767225600`, so the system's camera opens Swirl with it.
public struct PairingLink: Sendable, Hashable {
  public static let maximumAddresses = 8

  public var server: Data
  public var secret: Data
  public var addresses: [RemoteAddress]
  /// The server's name in the home network, for finding it when none of its addresses work.
  public var service: String?
  public var name: String
  public var expires: Date

  public init(server: Data, secret: Data, addresses: [RemoteAddress], service: String?, name: String, expires: Date) {
    self.server = server
    self.secret = secret
    self.addresses = addresses
    self.service = service
    self.name = name
    self.expires = expires
  }

  public var text: String {
    var items = [("v", "1"), ("k", server.base64URL), ("s", secret.base64URL)]
    items += addresses.map { ("a", $0.description) }
    if let service { items.append(("b", service)) }
    items.append(("n", name))
    items.append(("e", String(Int64(expires.timeIntervalSince1970))))
    // Everything but letters, digits and "-._~" is escaped, so a name with "&" or "=" in it stays one value.
    let allowed = CharacterSet(charactersIn: "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789-._~")
    return "swirl://pair?" + items.map { "\($0.0)=\($0.1.addingPercentEncoding(withAllowedCharacters: allowed) ?? "")" }.joined(separator: "&")
  }

  /// Reads what a camera saw. Anything else than one of these links gives nil, however it was made.
  public init?(_ text: String) {
    guard text.utf8.count <= 2_048, let components = URLComponents(string: text.trimmingCharacters(in: .whitespacesAndNewlines)),
      components.scheme?.lowercased() == "swirl", components.host?.lowercased() == "pair", let items = components.queryItems, items.count <= 32
    else { return nil }
    func value(_ name: String) -> String? { items.first { $0.name == name }?.value }
    guard value("v").flatMap(Int.init) == 1, let server = value("k").flatMap({ Data(base64URL: $0) }), server.count == 32,
      let secret = value("s").flatMap({ Data(base64URL: $0) }), secret.count == 16, let seconds = value("e").flatMap(Int64.init),
      // A time that a Date holds exactly, so that the link can be written again: Int64.max would come back as 2^63 and trap.
      (0...(Int64(1) << 40)).contains(seconds)
    else { return nil }
    let addresses = items.filter { $0.name == "a" }.compactMap { $0.value.flatMap { RemoteAddress($0) } }
    // A Bonjour name that nothing is left of once cleaned can't be looked for.
    let service = value("b").map { Text.clean($0, limit: 63) }.flatMap { $0.isEmpty ? nil : $0 }
    guard !addresses.isEmpty || service != nil, addresses.count <= Self.maximumAddresses else { return nil }
    self.init(
      server: server, secret: secret, addresses: addresses, service: service,
      name: Text.clean(value("n") ?? "", limit: DeviceDescription.limit), expires: Date(timeIntervalSince1970: TimeInterval(seconds)))
  }

  /// What the device proves with: that it knows the secret, on this connection, between these two keys.
  static func proof(secret: Data, client: Data, server: Data, binding: Data) -> Data {
    let message = CPace.lengthValues(Data("SwirlQR1".utf8), client, server, binding)
    return Data(HMAC<SHA256>.authenticationCode(for: message, using: SymmetricKey(data: secret)))
  }
}

/// A chance to pair, which the server opens when the person asks for it: one QR code and one typed code, which work for five
/// minutes and only once.
public struct PairingInvitation: Sendable, Hashable {
  public static let lifetime: TimeInterval = 300

  public let link: PairingLink
  /// Eight digits, for a device without a camera.
  public let code: String
  /// What the new device may do.
  public let rights: RemoteRight

  public var expires: Date { link.expires }

  /// The code as it's shown: "1234 5678".
  public var shownCode: String { String(code.prefix(4)) + " " + String(code.dropFirst(4)) }

  init(server: Data, addresses: [RemoteAddress], service: String?, name: String, rights: RemoteRight, now: Date) {
    link = PairingLink(server: server, secret: .random(16), addresses: addresses, service: service, name: name, expires: now.addingTimeInterval(Self.lifetime))
    code = Self.makeCode()
    self.rights = rights
  }

  static func makeCode() -> String {
    var generator = SystemRandomNumberGenerator()
    let digits = String(UInt32.random(in: 0..<100_000_000, using: &generator))
    return String(repeating: "0", count: 8 - digits.count) + digits
  }

  /// The code as it was typed: spaces and dashes are left out, and digits of any script count.
  public static func normalize(_ typed: String) -> String? {
    var digits = ""
    for character in typed {
      if character.isWhitespace || character == "-" || character == "–" || character == "." { continue }
      guard character.isNumber, let value = character.wholeNumberValue, (0...9).contains(value) else { return nil }
      digits += String(value)
      if digits.count > 8 { return nil }
    }
    return digits.count == 8 ? digits : nil
  }
}
