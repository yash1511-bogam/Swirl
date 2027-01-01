import Foundation
import RemoteKit

/// Pairing with a Swirl server by its eight-digit code. Kotlin holds the TLS connection and speaks the language; only
/// CPace's arithmetic happens here, with RemoteKit's own code, so that it exists once (Docs/REMOTE.md).
extension Engine {
  /// Pairings that wait for the server's answer, by an id of their own. Their secret scalar never leaves Swift.
  private static var codePairings: [String: (pairing: CodePairingClient, started: Date)] = [:]

  /// `pairingCode.start` {code, client, server, session} → {id, share}; `pairingCode.finish` {id, share, confirm} → {confirm};
  /// `pairingCode.cancel` {id}. Keys, shares and proofs are base64; `client` and `server` are the SHA-256 of each side's
  /// SubjectPublicKeyInfo as TLS showed them, and `session` the connection's 32 bytes from the TLS exporter.
  func pairingCall(_ method: String, _ a: Arguments) throws -> Any? {
    let now = Date()
    // A pairing step has 60 seconds on the server; whatever is older here was given up.
    Self.codePairings = Self.codePairings.filter { now.timeIntervalSince($0.value.started) < 120 }
    switch method {
    case "pairingCode.start":
      guard Self.codePairings.count < 4 else { throw RemoteError.busy }
      let typed = try a.text("code")
      guard PairingInvitation.normalize(typed) != nil else { throw RemoteError.malformedCode }
      guard let client = Self.bytes(a, "client"), let server = Self.bytes(a, "server"), let session = Self.bytes(a, "session"),
        let pairing = CodePairingClient(code: typed, client: client, server: server, session: session)
      else { throw RemoteError.invalidArgument("session") }
      let id = UUID().uuidString
      Self.codePairings[id] = (pairing, now)
      return ["id": id, "share": pairing.share.base64EncodedString()]
    case "pairingCode.finish":
      // Taken out either way: one share is one try, as on the server.
      guard let pairing = Self.codePairings.removeValue(forKey: try a.text("id"))?.pairing else { throw RemoteError.expired }
      guard let share = Self.bytes(a, "share"), let confirmation = Self.bytes(a, "confirm"),
        let own = pairing.finish(serverShare: share, serverConfirmation: confirmation)
      else { throw RemoteError.wrongCode }
      return ["confirm": own.base64EncodedString()]
    case "pairingCode.cancel":
      Self.codePairings[try a.text("id")] = nil
      return nil
    default: throw BridgeError.unknownMethod(method)
    }
  }

  private static func bytes(_ a: Arguments, _ key: String) -> Data? {
    guard let text = a.optionalText(key), text.utf8.count <= 128 else { return nil }
    return Data(base64Encoded: text)
  }
}
