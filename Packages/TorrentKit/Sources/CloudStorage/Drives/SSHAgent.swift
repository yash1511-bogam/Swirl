#if os(macOS)
import Darwin
import Foundation
import Synchronization

/// Swirl's own SSH agent for macOS's ssh (draft-ietf-sshm-ssh-agent), for what the system's ssh-agent can't hold: a key in
/// the Secure Enclave, which signs where it is, and with it an imported key and a certificate. It listens on a socket in the
/// connection's private folder, answers only processes of this user, lists its keys, and signs nothing but requests to sign
/// in with one of them. Each message is at most 256 KB, and a client that says nothing for 30 seconds is let go.
final class SSHAgent: @unchecked Sendable {
  private enum Signer {
    case device(DeviceKey)
    case imported(SSHUserKey)
  }

  private struct Identity {
    let blob: Data
    let comment: String
    let signer: Signer
  }

  private let path: String
  private let server: String
  private let identities: [Identity]
  private let signer: DeviceKeySigner
  private let listener: Int32
  private let isOver = Mutex(false)

  /// - Parameters:
  ///   - url: Where the socket goes. Its path has to be shorter than 104 bytes.
  ///   - certificate: For one of the keys, which is then offered first.
  ///   - server: Named in the system's question before the Secure Enclave signs.
  init(at url: URL, device: DeviceKey?, imported: SSHUserKey?, certificate: UserCertificate?, server: String, signer: DeviceKeySigner = .shared) throws {
    var identities: [Identity] = []
    var keys: [(Data, String, Signer)] = []
    if let device { keys.append((device.publicKey, device.comment, .device(device))) }
    if let imported { keys.append((imported.publicKey, "", .imported(imported))) }
    for (blob, comment, signer) in keys {
      if let certificate, certificate.isFor(blob), certificate.certificate.isValid() {
        identities.append(Identity(blob: certificate.certificate.blob, comment: certificate.comment, signer: signer))
      }
      identities.append(Identity(blob: blob, comment: comment, signer: signer))
    }
    self.identities = identities
    self.server = server
    self.signer = signer
    let path = url.path
    self.path = path

    let socket = Darwin.socket(AF_UNIX, SOCK_STREAM, 0)
    guard socket >= 0 else { throw CloudError.busy }
    var address = sockaddr_un()
    let size = MemoryLayout.size(ofValue: address.sun_path)
    guard path.utf8.count < size else {
      Darwin.close(socket)
      throw CloudError.busy
    }
    address.sun_family = sa_family_t(AF_UNIX)
    address.sun_len = UInt8(MemoryLayout<sockaddr_un>.size)
    withUnsafeMutableBytes(of: &address.sun_path) { bytes in
      for (index, byte) in path.utf8.enumerated() { bytes[index] = byte }
      bytes[path.utf8.count] = 0
    }
    let bound = withUnsafePointer(to: &address) { $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { bind(socket, $0, socklen_t(MemoryLayout<sockaddr_un>.size)) } }
    guard bound == 0, chmod(path, 0o600) == 0, listen(socket, 4) == 0 else {
      Darwin.close(socket)
      throw CloudError.busy
    }
    listener = socket
    Thread.detachNewThread { [self] in accepting() }
  }

  deinit { stop() }

  func stop() {
    let wasOver = isOver.withLock { isOver -> Bool in
      defer { isOver = true }
      return isOver
    }
    guard !wasOver else { return }
    // A connection of its own wakes the thread that waits for one, which then sees that it's over.
    let socket = Darwin.socket(AF_UNIX, SOCK_STREAM, 0)
    if socket >= 0 {
      var address = sockaddr_un()
      address.sun_family = sa_family_t(AF_UNIX)
      address.sun_len = UInt8(MemoryLayout<sockaddr_un>.size)
      withUnsafeMutableBytes(of: &address.sun_path) { bytes in
        for (index, byte) in path.utf8.enumerated() { bytes[index] = byte }
        bytes[path.utf8.count] = 0
      }
      _ = withUnsafePointer(to: &address) { $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { connect(socket, $0, socklen_t(MemoryLayout<sockaddr_un>.size)) } }
      Darwin.close(socket)
    }
    unlink(path)
  }

  private func accepting() {
    defer { Darwin.close(listener) }
    while !isOver.withLock({ $0 }) {
      let client = accept(listener, nil, nil)
      guard client >= 0 else {
        if errno == EINTR || errno == ECONNABORTED { continue }
        return
      }
      guard !isOver.withLock({ $0 }) else {
        Darwin.close(client)
        return
      }
      Thread.detachNewThread { [self] in serve(client) }
    }
  }

  private func serve(_ client: Int32) {
    defer { Darwin.close(client) }
    // Only this user's processes, such as the ssh Swirl started. The folder is the user's alone anyway.
    var user: uid_t = 0, group: gid_t = 0
    guard getpeereid(client, &user, &group) == 0, user == getuid() else { return }
    var patience = timeval(tv_sec: 30, tv_usec: 0)
    _ = setsockopt(client, SOL_SOCKET, SO_RCVTIMEO, &patience, socklen_t(MemoryLayout<timeval>.size))
    var yes: Int32 = 1
    _ = setsockopt(client, SOL_SOCKET, SO_NOSIGPIPE, &yes, socklen_t(MemoryLayout<Int32>.size))
    while !isOver.withLock({ $0 }) {
      guard let header = read(client, 4) else { return }
      let length = Int(header.reduce(0) { $0 << 8 | UInt32($1) })
      guard (1...262_144).contains(length), let message = read(client, length) else { return }
      var reply = answer(message)
      defer { reply.wipe() }
      var framed = SSHWriter(capacity: 4 + reply.count)
      framed.string(reply)
      defer { framed.wipe() }
      guard write(client, framed.data) else { return }
    }
  }

  /// The answer to one message: the keys, a signature, or SSH_AGENT_FAILURE for anything else.
  private func answer(_ message: Data) -> Data {
    let failure = Data([5])
    var reader = SSHReader(Data(message.dropFirst()))
    switch message.first {
    case 11:
      var writer = SSHWriter(12)
      writer.integer(UInt32(identities.count))
      for identity in identities {
        writer.string(identity.blob)
        writer.string(identity.comment)
      }
      return writer.data
    case 13:
      guard let blob = try? reader.string(), let data = try? reader.string(), let flags = try? reader.integer(), reader.isAtEnd,
        let identity = identities.first(where: { $0.blob == blob }), Self.isSigningIn(data, with: blob)
      else { return failure }
      guard let signature = sign(data, identity, flags: flags) else { return failure }
      var writer = SSHWriter(14)
      writer.string(signature)
      return writer.data
    default:
      // Extensions such as session-bind@openssh.com, and adding or removing keys, aren't for this agent.
      return failure
    }
  }

  /// Whether what's to be signed is a request to sign in with this key (RFC 4252 7), as ssh sends it: the connection's
  /// identifier, then the request, also in the form that names the server's key (OpenSSH's publickey-hostbound-v00).
  static func isSigningIn(_ data: Data, with blob: Data) -> Bool {
    var reader = SSHReader(data)
    guard let session = try? reader.string(), (16...64).contains(session.count), (try? reader.byte()) == 50, (try? reader.string()) != nil,
      (try? reader.text()) == "ssh-connection", let method = try? reader.text(), (try? reader.byte()) == 1, (try? reader.text()) != nil,
      (try? reader.string()) == blob
    else { return false }
    switch method {
    case "publickey": return reader.isAtEnd
    case "publickey-hostbound-v00@openssh.com": return (try? reader.string()) != nil && reader.isAtEnd
    default: return false
    }
  }

  /// The signature as SSH sends it. RSA only with SHA-2, which ssh asks for with flags 2 or 4.
  private func sign(_ data: Data, _ identity: Identity, flags: UInt32) -> Data? {
    switch identity.signer {
    case .imported(let key):
      let algorithms = key.algorithms
      let algorithm: String
      if algorithms.contains("rsa-sha2-512") {
        guard flags & 0b110 != 0 else { return nil }
        algorithm = flags & 4 != 0 ? "rsa-sha2-512" : "rsa-sha2-256"
      } else {
        guard let first = algorithms.first else { return nil }
        algorithm = first
      }
      return try? key.sign(data, algorithm)
    case .device(let key):
      // The thread waits while the system asks the person, as ssh does for its answer.
      let result = Answer(), done = DispatchSemaphore(value: 0)
      let server = server, signer = signer
      Task {
        let signature = try? await key.sign(data, for: server, signer: signer)
        result.value.withLock { $0 = signature }
        done.signal()
      }
      guard done.wait(timeout: .now() + 150) == .success else { return nil }
      return result.value.withLock { $0 }
    }
  }

  private final class Answer: Sendable {
    let value = Mutex<Data?>(nil)
  }

  private func read(_ client: Int32, _ count: Int) -> Data? {
    var data = Data(count: count), have = 0
    while have < count {
      let got = data.withUnsafeMutableBytes { Darwin.read(client, $0.baseAddress! + have, count - have) }
      guard got > 0 else { return nil }
      have += got
    }
    return data
  }

  private func write(_ client: Int32, _ data: Data) -> Bool {
    var sent = 0
    while sent < data.count {
      let wrote = data.withUnsafeBytes { Darwin.write(client, $0.baseAddress! + sent, data.count - sent) }
      guard wrote > 0 else { return false }
      sent += wrote
    }
    return true
  }
}
#endif
