import Foundation

/// What an SFTP connection can have beyond its fields: a key in this device's secure hardware, a certificate for the
/// person's key, authorities whose host certificates prove the server, and a server it's reached through, like OpenSSH's
/// ProxyJump. Connections from before have none of it, and open as they did.
public struct SSHOptions: Codable, Sendable, Hashable {
  /// Signs in instead of `privateKey`, or besides it.
  public var deviceKey: DeviceKey?
  /// The certificate for the person's key, made or imported, as OpenSSH's -cert.pub file has it.
  public var certificate: String?
  /// Authorities whose host certificates prove the server: lines of known_hosts with "@cert-authority", or bare public keys.
  public var authorities: [String]?
  /// The one server in between, as a connection of its own: its fields, its saved key, and its own key or certificate.
  private var through: [CloudAccount]?

  public init(deviceKey: DeviceKey? = nil, certificate: String? = nil, authorities: [String]? = nil, jumpHost: CloudAccount? = nil) {
    self.deviceKey = deviceKey
    self.certificate = certificate
    self.authorities = authorities
    self.jumpHost = jumpHost
  }

  /// The server it's reached through. It can't have one of its own.
  public var jumpHost: CloudAccount? {
    get { through?.first }
    set {
      var server = newValue
      if var options = server?.ssh {
        options.through = nil
        server?.ssh = options
      }
      through = server.map { [$0] }
    }
  }

  public var isEmpty: Bool { deviceKey == nil && (certificate ?? "").isEmpty && (authorities ?? []).isEmpty && through == nil }

  /// The authorities that read as such.
  var hostAuthorities: [HostAuthority] { (authorities ?? []).compactMap(HostAuthority.init) }

  /// An authority as the forms show it: the line it came as, its key's fingerprint, and the names it vouches for, or nil for
  /// this connection's own server.
  public struct Authority: Sendable, Hashable {
    public let line: String
    public let fingerprint: String
    public let names: String?
  }

  public var trustedAuthorities: [Authority] {
    (authorities ?? []).compactMap { line in HostAuthority(line).map { Authority(line: line, fingerprint: $0.fingerprint, names: $0.patterns) } }
  }
}

extension CloudAccount {
  /// The server's name and port, as the person typed them or pasted a whole address.
  var sshTarget: (host: String, port: UInt16) {
    let text = self[.host]
    let url = text.contains("://") ? URL(string: text) : nil
    let host = url?.host() ?? text.split(separator: "/").first.map(String.init) ?? text
    return (host, UInt16(self[.port]) ?? url?.port.flatMap { UInt16(exactly: $0) } ?? 22)
  }

  /// Whether there's something the server can be known by: saved keys, or an authority that vouches for it.
  public var knowsServer: Bool { hostKey?.isEmpty == false || ssh?.hostAuthorities.isEmpty == false }

  /// The connection with the keys to save for its servers once the person said yes. The server in between, if there is
  /// one, is checked on its own first, then the server itself through it. `confirmed` is for whichever of them waits, and a key
  /// the person said yes to in the last minutes counts as saved, so the first isn't asked about again while the second waits.
  /// A server that an authority vouches for with a valid certificate needs no yes, and no key is saved for it.
  /// - Throws: As `confirmedServerKey`, for the server that's asked about, or `untrustedHostCertificate`.
  public func confirmingServers(_ confirmed: String?, saved: String?) async throws -> CloudAccount {
    var account = self, confirmed = confirmed?.trimmingCharacters(in: .whitespacesAndNewlines)
    if var jump = account.ssh?.jumpHost {
      let (lines, isUsed) = try await jump.confirmedServerKeys(confirmed, saved: jump.hostKey)
      jump.hostKey = lines
      if isUsed { confirmed = nil }
      account.ssh?.jumpHost = jump
    }
    if confirmed?.isEmpty != false, account.ssh?.hostAuthorities.isEmpty == false {
      do {
        try await SecureShell.certify(account)
        account.hostKey = saved ?? ""
        return account
      } catch CloudError.noEncryption {
        // No certificate of a kind Swirl takes: the server's key is said yes to, as for any other.
      }
    }
    account.hostKey = try await account.confirmedServerKeys(confirmed, saved: saved).lines
    return account
  }
}
