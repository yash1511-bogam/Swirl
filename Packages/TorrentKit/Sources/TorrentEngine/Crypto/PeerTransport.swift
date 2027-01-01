import Foundation
import Synchronization

/// A peer byte stream over any `PeerChannel`, optionally RC4-encrypted after a Message Stream Encryption handshake.
///
/// Reads come from a single task (the peer's read loop). Writes may come from several tasks,
/// so encryption and submission to the channel happen under one lock to keep the cipher
/// stream in the same order as the bytes on the wire.
final class PeerTransport: Sendable {
  let channel: any PeerChannel
  let isEncrypted: Bool
  private let readState: Mutex<ReadState>
  private let writeCipher: Mutex<RC4?>

  private struct ReadState {
    var cipher: RC4?
    /// Bytes received from the wire but not yet consumed (still enciphered).
    var raw = Data()
    /// Bytes already deciphered (for example, the initial payload of an MSE handshake).
    var plain = Data()
  }

  init(channel: any PeerChannel, encryptor: RC4? = nil, decryptor: RC4? = nil, raw: Data = Data(), plain: Data = Data()) {
    self.channel = channel
    isEncrypted = encryptor != nil
    readState = Mutex(ReadState(cipher: decryptor, raw: raw, plain: plain))
    writeCipher = Mutex(encryptor)
  }

  var remoteAddress: PeerAddress? { channel.remoteAddress }
  /// Which way the connection goes: TCP, uTP or through a proxy.
  var kind: PeerChannelKind { channel.kind }

  func read(exactly count: Int) async throws -> Data {
    guard count > 0 else { return Data() }
    var output = readState.withLock { state -> Data in
      var out = Data()
      if !state.plain.isEmpty {
        let take = min(count, state.plain.count)
        out.append(state.plain.prefix(take))
        state.plain.removeFirst(take)
      }
      if out.count < count, !state.raw.isEmpty {
        let take = min(count - out.count, state.raw.count)
        let chunk = Data(state.raw.prefix(take))
        state.raw.removeFirst(take)
        out.append(state.cipher.map { var c = $0; let d = c.process(chunk); state.cipher = c; return d } ?? chunk)
      }
      return out
    }
    if output.count < count {
      let received = try await channel.receive(exactly: count - output.count)
      let deciphered = readState.withLock { state -> Data in
        guard var cipher = state.cipher else { return received }
        let d = cipher.process(received)
        state.cipher = cipher
        return d
      }
      output.append(deciphered)
    }
    return output
  }

  func write(_ data: Data) async throws {
    let channel = self.channel
    try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
      // The channel only takes the bytes here and doesn't wait, so the lock is held for no longer than enciphering takes.
      writeCipher.withLock { cipher in
        var payload = data
        if var c = cipher {
          payload = c.process(data)
          cipher = c
        }
        channel.enqueue(payload) { error in
          if let error { continuation.resume(throwing: error) } else { continuation.resume() }
        }
      }
    }
  }

  func close() { channel.close() }
}
