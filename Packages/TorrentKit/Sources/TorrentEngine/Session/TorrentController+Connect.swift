import Foundation

/// Connecting to peers. Every connection comes from the session's `NetworkFactory`, which asks its policy first.
///
/// TCP and uTP go side by side: the plan says which kind starts and when the other follows (`ConnectionPlan`), the
/// first that's open stays, and the session remembers for a while what worked with that address. Encryption is
/// negotiated on whichever won, as on TCP alone.
extension TorrentController {
  func connect(to address: PeerAddress, source: PeerSource) {
    let hashes = infoHashes
    let peerID = ourPeerID
    let ours = Handshake.ours(infoHash: hashes.wire, peerID: peerID, supportsV2: hashes.v2 != nil)
    let configuration = environment.configuration()
    let encryption = configuration.encryption
    let environment = self.environment
    // Unknown for a link until its metadata is there.
    let isPrivate = info?.isPrivate
    let transports = environment.network.transports
    let plan = transports.plan(for: address, mode: configuration.transports.mode, isPrivate: isPrivate, factory: environment.network.factory)
    Task.detached(priority: .utility) { [weak self] in
      do {
        let transport = try await Self.openOutgoing(
          address: address, handshake: ours, encryption: encryption, plan: plan, transports: transports, factory: environment.network.factory,
          isPrivate: isPrivate, handshakes: environment.network.handshakes)
        let theirs: Handshake
        do {
          let limit = transport.channel.closeAfter(.seconds(10))
          defer { limit.cancel() }
          theirs = try Handshake.decode(try await transport.read(exactly: Handshake.length))
          guard hashes.matches(wireHash: theirs.infoHash) else { throw ChannelError.protocolViolation("wrong torrent") }
          guard theirs.peerID != peerID else { throw ChannelError.protocolViolation("connected to self") }
        } catch {
          transport.close()
          throw error
        }
        guard let self else {
          transport.close()
          environment.connections.release()
          return
        }
        await self.attach(transport: transport, handshake: theirs, address: address, incoming: false, source: source)
      } catch {
        Trace.log("connect \(address) failed: \(error)")
        environment.connections.release()
        // One that got no answer may still be met halfway: TorrentController+Holepunch.swift.
        await self?.connectionFailed(address, after: error)
      }
    }
  }

  /// Opens a connection to `address` the way `plan` says, then encryption and the handshake on it. Encryption's
  /// Diffie-Hellman step takes a token of `handshakes`, the session's budget for them. Each attempt of the plan waits
  /// `timeout` for its answer.
  static func openOutgoing(
    address: PeerAddress, handshake: Handshake, encryption: EncryptionMode, plan: ConnectionPlan, transports: PeerTransports,
    factory: NetworkFactory, isPrivate: Bool?, handshakes: HandshakeBudget? = nil, timeout: Duration = .seconds(9)
  ) async throws -> PeerTransport {
    let won = try await transports.race(plan, to: address, isPrivate: isPrivate, factory: factory, timeout: timeout)
    var channel = won.channel
    if encryption != .disabled {
      let limit = channel.closeAfter(.seconds(10))
      do {
        let encrypted = try await MSE.initiate(
          channel: channel, skey: handshake.infoHash, initialPayload: handshake.encoded(), allowPlaintext: encryption == .prefer,
          budget: handshakes)
        limit.cancel()
        return encrypted
      } catch MSE.Failure.busy where encryption == .prefer {
        // No token came in time, and nothing was sent yet: this connection goes on without encryption.
        limit.cancel()
      } catch {
        limit.cancel()
        channel.close()
        if encryption == .require { throw error }
        // Fall back to a plaintext connection, of the kind that won: someone who can't be reached one way can't be reached
        // without encryption that way either.
        channel = try await transports.open(won.kind, to: address, isPrivate: isPrivate, factory: factory)
      }
    }
    let transport = PeerTransport(channel: channel)
    do {
      try await transport.write(handshake.encoded())
    } catch {
      transport.close()
      throw error
    }
    return transport
  }
}
