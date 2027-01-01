import Foundation
@testable import RemoteKit

extension RemoteFuzz {
  // MARK: Pairing

  /// What pairing reads from others, the first byte says which: a QR code's link, which a camera or a web page hands over;
  /// a typed code and CPace's shares with it, of an honest side, of one with another code, and of the input's own; and a
  /// message with the devices and servers it describes.
  ///
  /// A link that's taken has a key, a secret and addresses that are what they say, names that can be shown as they are, and
  /// reads the same once written again. The same code gives both sides the same key, and another code, a changed proof or a
  /// point of low order never does.
  static func pairing(_ input: Data) throws {
    guard let selector = input.first else { return }
    let rest = Data(input.dropFirst())
    let text = String(decoding: rest, as: UTF8.self)
    switch selector % 3 {
    case 0:
      guard let link = PairingLink(text) else { return }
      guard link.server.count == 32, link.secret.count == 16, link.addresses.count <= PairingLink.maximumAddresses, !link.addresses.isEmpty || link.service != nil
      else { throw Violation("a pairing link was taken with \(link.addresses.count) addresses") }
      for address in link.addresses where RemoteAddress(address.description) != address { throw Violation("the address \(address) doesn't read back") }
      for shown in [link.name] + [link.service].compactMap({ $0 }) where !isShowable(shown, limit: DeviceDescription.limit) {
        throw Violation("\"\(shown)\" would be shown as a name")
      }
      guard let again = PairingLink(link.text), again.server == link.server, again.secret == link.secret, again.addresses == link.addresses,
        again.expires == link.expires
      else { throw Violation("a pairing link doesn't read the same once written again") }
    case 1:
      let typed = PairingInvitation.normalize(text)
      if let typed, typed.count != 8 || !typed.unicodeScalars.allSatisfy({ (0x30...0x39).contains($0.value) }) { throw Violation("a code was read as \(typed)") }
      let code = typed ?? String(text.prefix(16))
      let client = Data(rest.prefix(32)), server = Data(rest.dropFirst(32).prefix(32)), session = Data(rest.dropFirst(64).prefix(32))
      guard let initiator = CodePairing.Initiator(code: code, client: client, server: server, session: session),
        let responder = CodePairing.Responder(code: code, client: client, server: server, session: session, clientShare: initiator.share)
      else { throw Violation("two honest sides couldn't pair with the code \(code)") }
      guard let proof = initiator.finish(serverShare: responder.share, serverConfirmation: responder.confirmation), proof == responder.expected else {
        throw Violation("the same code didn't give both sides the same key")
      }
      var changed = responder.confirmation
      changed[changed.startIndex] ^= 1 | (rest.first ?? 0)
      if initiator.finish(serverShare: responder.share, serverConfirmation: changed) != nil { throw Violation("a changed proof was taken") }
      if let other = CodePairing.Responder(code: code + "0", client: client, server: server, session: session, clientShare: initiator.share),
        initiator.finish(serverShare: other.share, serverConfirmation: other.confirmation) != nil
      {
        throw Violation("another code gave the same key")
      }
      // The input's own share and proof, and points of low order, which must never give a key.
      let share = Data(rest.suffix(32))
      if share.count == 32 {
        _ = CodePairing.Responder(code: code, client: client, server: server, session: session, clientShare: share)
        _ = initiator.finish(serverShare: share, serverConfirmation: Data(rest.prefix(32)))
      }
      for point in [Data(count: 32), Data([1]) + Data(count: 31)] where CPace.multiply(initiator.scalar, point) != nil {
        throw Violation("a point of low order gave a key")
      }
    default:
      guard let message = try? Wire.parse(rest) else { return }
      guard !message.type.isEmpty, message.type.utf8.count <= 32 else { throw Violation("a message of type \(message.type) was taken") }
      let device = DeviceDescription(message["device"], fallbackName: "Device")
      let server = RemoteServerInfo(message["server"])
      var names = [device.name, server.name]
      if let summary = RemoteDeviceSummary(message["device"]) { names.append(summary.name) }
      for name in names where !isShowable(name, limit: DeviceDescription.limit) { throw Violation("\"\(name)\" would be shown as a name") }
      for item in Wire.strings(message["items"], limit: 16) where item.utf8.count > 64 { throw Violation("an item of \(item.utf8.count) bytes was taken") }
      let offered = (message["versions"]?.arrayValue ?? []).compactMap(\.intValue)
      if let chosen = RemoteProtocol.choose(offered), !offered.contains(chosen) || !RemoteProtocol.versions.contains(chosen) {
        throw Violation("version \(chosen) was chosen of \(offered)")
      }
    }
  }

  /// Text from another device that's shown: nothing that controls or turns text around, and no longer than its limit.
  static func isShowable(_ text: String, limit: Int) -> Bool {
    text.count <= limit
      && !text.unicodeScalars.contains { scalar in
        guard scalar.value != 0x200C, scalar.value != 0x200D else { return false }
        switch scalar.properties.generalCategory {
        case .control, .format, .lineSeparator, .paragraphSeparator, .surrogate, .privateUse, .unassigned: return true
        default: return false
        }
      }
  }

  static var pairingSeeds: [Data] {
    let addresses = ["192.168.1.5:7443", "[fd00::5]:7443", "nas.local:7443"].compactMap { RemoteAddress($0) }
    let link = PairingLink(
      server: Data(repeating: 7, count: 32), secret: Data(repeating: 9, count: 16), addresses: addresses, service: "Swirl on Mac",
      name: "Anna\u{202E}s Mac\u{0007}", expires: Date(timeIntervalSince1970: 1_767_225_600))
    let message = "{\"type\":\"hello\",\"versions\":[1,2,99],\"device\":{\"name\":\"Pho\u{200F}ne\",\"system\":\"iOS\",\"app\":\"2.0\","
      + "\"id\":\"6B29FC40-CA47-1067-B31D-00DD010662DA\",\"rights\":\"control\"},\"server\":{\"name\":\"Mac\",\"addresses\":[\"10.0.0.2:7443\"]},"
      + "\"items\":[\"a\",\"\(String(repeating: "b", count: 80))\"]}"
    return [
      Data([0]) + Data(link.text.utf8),
      Data([0]) + Data(link.text.replacingOccurrences(of: "e=1767225600", with: "e=-1").utf8),
      Data([1]) + Data("1234 5678".utf8) + Data(repeating: 0x42, count: 96),
      Data([1]) + Data("١٢٣٤-٥٦٧٨".utf8) + Data(repeating: 0, count: 96),
      Data([2]) + Data(message.utf8),
    ]
  }

  // MARK: The web page's guard

  /// A browser's request to the server's web page: method, Host, Origin and Sec-Fetch-Site, then the server's own names, a
  /// line each, with "-" for a header that isn't there. Only the server's own names are answered, nothing from another site's
  /// page, and nothing that changes something unless it came from the server's own page.
  static func webGuard(_ input: Data) throws {
    let lines = String(decoding: input, as: UTF8.self).split(separator: "\n", omittingEmptySubsequences: false).map(String.init)
    func field(_ index: Int) -> String? { index < lines.count && lines[index] != "-" ? lines[index] : nil }
    let method = field(0) ?? "GET", host = field(1), origin = field(2), site = field(3)
    let hosts = Set(lines.dropFirst(4).prefix(8))
    guard WebGuard.allows(method: method, host: host, origin: origin, fetchSite: site, hosts: hosts) else { return }
    guard let host, hosts.contains(where: { $0.lowercased() == host.lowercased() }) else { throw Violation("a request for \(host ?? "no host") was answered") }
    let fetched = site?.lowercased()
    guard fetched != "cross-site", fetched != "same-site", method.uppercased() != "OPTIONS" else { throw Violation("a \(method) from \(site ?? "-") was answered") }
    if !["GET", "HEAD"].contains(method.uppercased()) {
      guard origin?.lowercased() == "https://" + host.lowercased(), fetched == nil || fetched == "same-origin" else {
        throw Violation("a \(method) from \(origin ?? "no origin") was answered")
      }
    }
  }

  static var guardSeeds: [Data] {
    [
      "GET\n192.168.1.5:7443\n-\nnone\n192.168.1.5:7443\nmac-mini.local:7443",
      "POST\nMAC-MINI.local:7443\nhttps://mac-mini.local:7443\nsame-origin\nmac-mini.local:7443",
      "POST\nevil.example:7443\nhttps://evil.example:7443\n-\n192.168.1.5:7443",
      "delete\n192.168.1.5:7443\nnull\ncross-site\n192.168.1.5:7443", "OPTIONS\n192.168.1.5:7443\n-\n-\n192.168.1.5:7443",
    ].map { Data($0.utf8) }
  }

  // MARK: Redaction

  /// What leaves the server is scrubbed of passwords (Redaction). As JSON, no member named like a secret is left at any
  /// depth, but for flags that say whether one is saved. As text, a line each of what comes before, a user name and what comes after, the first two after a tab each:
  /// every address made of them with a password loses the password, wherever it is in the text and however many there are.
  static func redaction(_ input: Data) throws {
    if let value = try? JSONValue(parsing: input, depth: 32) { try checkScrubbed(Redaction.scrub(value)) }
    let whole = String(decoding: input, as: UTF8.self)
    let marker = "Pw~" + String(whole.filter { ("a"..."z").contains($0) }.prefix(8)) + "~"
    var text = ""
    for line in whole.replacingOccurrences(of: "~", with: "").split(separator: "\n").prefix(16) {
      let parts = line.split(separator: "\t", maxSplits: 2, omittingEmptySubsequences: false)
      let before = String(parts[0]), after = parts.count > 2 ? String(parts[2]) : ""
      let user = parts.count > 1 ? String(parts[1].filter { !"/?#".contains($0) }) : "anna"
      text += before + "ftp://" + user + ":" + marker + "@nas.local/" + after + " "
    }
    guard !text.isEmpty else { return }
    let scrubbed = Redaction.withoutPassword(text)
    guard !scrubbed.contains(marker) else { throw Violation("a password was left in \"\(scrubbed.prefix(200))\"") }
    guard case .object(let members) = Redaction.scrub(.object(["note": .string(text), "password": .string(marker)])), members["password"] == nil,
      members["note"]?.stringValue?.contains(marker) == false
    else { throw Violation("a password was left in a message") }
  }

  private static func checkScrubbed(_ value: JSONValue) throws {
    switch value {
    case .object(let members):
      // Only a flag, which says whether a secret is saved, may keep a name like that.
      let left = members.first { name, member in
        if case .bool = member { return false }
        return Redaction.isSecret(name)
      }
      if let name = left?.key { throw Violation("the member \(name) was left") }
      for member in members.values { try checkScrubbed(member) }
    case .array(let items):
      for item in items { try checkScrubbed(item) }
    default:
      break
    }
  }

  static var redactionSeeds: [Data] {
    [
      "{\"server\":{\"Password\":\"x\",\"pass_phrase\":1,\"list\":[{\"apiKey\":\"k\",\"url\":\"sftp://a:b@c/\"}],\"token\":\"t\"}}",
      "see ftp://a@b/ first\tanna\tand then\nsmb://x/\t\t?q",
      "http://u:p@h/ and http://v:q@i/\tbob:x\t#frag",
    ].map { Data($0.utf8) }
  }
}
