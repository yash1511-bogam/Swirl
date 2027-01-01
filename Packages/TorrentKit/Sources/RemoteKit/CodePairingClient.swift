import Foundation

/// The device's half of pairing by code, for a device that speaks the connection itself and only borrows the arithmetic, such
/// as Android's app (Docs/REMOTE.md, "How each system builds it"). The secret scalar stays in here: only the share and the
/// proofs leave, so the language is written once and CPace only once.
public struct CodePairingClient: Sendable {
  /// Ya, which goes to the server in `pair`.
  public let share: Data
  private let initiator: CodePairing.Initiator

  /// - Parameters:
  ///   - typed: The code as the person typed it. Spaces and dashes are left out, and digits of every script count.
  ///   - client: The SHA-256 of this device's SubjectPublicKeyInfo, as TLS showed it.
  ///   - server: The SHA-256 of the server's, as TLS showed it.
  ///   - session: The connection's binding: 32 bytes from the TLS exporter with `RemoteProtocol.exporterLabel`.
  /// - Returns: Nil for a code that can't be one, or keys and a binding of another size.
  public init?(code typed: String, client: Data, server: Data, session: Data) {
    guard let code = PairingInvitation.normalize(typed), client.count == 32, server.count == 32, session.count == 32,
      let initiator = CodePairing.Initiator(code: code, client: client, server: server, session: session)
    else { return nil }
    self.initiator = initiator
    share = initiator.share
  }

  /// Checks the server's proof (`pairStep`), and gives the device's own for `pairConfirm`. Nil means another code, or someone
  /// in between, and then nothing may be sent.
  public func finish(serverShare: Data, serverConfirmation: Data) -> Data? {
    guard serverShare.count == 32, serverConfirmation.count == 32 else { return nil }
    return initiator.finish(serverShare: serverShare, serverConfirmation: serverConfirmation)
  }
}
