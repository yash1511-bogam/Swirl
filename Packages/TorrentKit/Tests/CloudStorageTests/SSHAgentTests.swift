#if os(macOS)
import CryptoKit
import Darwin
import Foundation
import Testing
@testable import CloudStorage

/// Swirl's own SSH agent, which macOS's ssh uses for keys in the Secure Enclave: OpenSSH's ssh-add lists what it has, and it
/// signs requests to sign in and nothing else, such as what ssh-keygen -Y would have it sign.
@Suite("SSH agent", .timeLimit(.minutes(1))) struct SSHAgentTests {
  private let folder = FileManager.default.temporaryDirectory.appending(path: "agent-\(UUID().uuidString.prefix(6))", directoryHint: .isDirectory)
  private let key = P256.Signing.PrivateKey()

  private func agent(certificate: UserCertificate? = nil) throws -> SSHAgent {
    try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
    return try SSHAgent(
      at: folder.appending(path: "own"), device: nil, imported: try SSHUserKey(key.pemRepresentation, passphrase: ""), certificate: certificate, server: "test")
  }

  private func run(_ tool: String, _ arguments: [String]) throws -> (status: Int32, output: String) {
    let process = Process(), output = Pipe()
    process.executableURL = URL(filePath: tool)
    process.arguments = arguments
    process.environment = ["SSH_AUTH_SOCK": folder.appending(path: "own").path, "PATH": "/usr/bin:/bin"]
    process.standardOutput = output
    process.standardError = FileHandle.nullDevice
    process.standardInput = FileHandle.nullDevice
    try process.run()
    let data = output.fileHandleForReading.readDataToEndOfFile()
    process.waitUntilExit()
    return (process.terminationStatus, String(decoding: data, as: UTF8.self))
  }

  /// One message there and its answer back, as ssh sends them.
  private func ask(_ message: Data) throws -> Data {
    let socket = Darwin.socket(AF_UNIX, SOCK_STREAM, 0)
    defer { Darwin.close(socket) }
    var address = sockaddr_un()
    address.sun_family = sa_family_t(AF_UNIX)
    let path = folder.appending(path: "own").path
    withUnsafeMutableBytes(of: &address.sun_path) { bytes in
      for (index, byte) in path.utf8.enumerated() { bytes[index] = byte }
    }
    let connected = withUnsafePointer(to: &address) { $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { connect(socket, $0, socklen_t(MemoryLayout<sockaddr_un>.size)) } }
    try #require(connected == 0)
    var framed = SSHWriter()
    framed.string(message)
    _ = framed.data.withUnsafeBytes { Darwin.write(socket, $0.baseAddress, $0.count) }
    var answer = Data(), buffer = [UInt8](repeating: 0, count: 65_536)
    while answer.count < 4 || answer.count < 4 + Int(answer.prefix(4).reduce(0) { $0 << 8 | UInt32($1) }) {
      let count = Darwin.read(socket, &buffer, buffer.count)
      guard count > 0 else { break }
      answer.append(contentsOf: buffer[0..<count])
    }
    return Data(answer.dropFirst(4))
  }

  private func signRequest(_ blob: Data, _ data: Data, flags: UInt32 = 0) -> Data {
    var writer = SSHWriter(13)
    writer.string(blob)
    writer.string(data)
    writer.integer(flags)
    return writer.data
  }

  /// What ssh asks it to sign: the connection's identifier, then the request to sign in with the key.
  private func signingIn(_ blob: Data, method: String = "publickey") -> Data {
    var writer = SSHWriter()
    writer.string(Data(repeating: 7, count: 32))
    writer.byte(50)
    writer.string("swirl")
    writer.string("ssh-connection")
    writer.string(method)
    writer.flag(true)
    writer.string("ecdsa-sha2-nistp256")
    writer.string(blob)
    if method != "publickey" { writer.string(Data("host key".utf8)) }
    return writer.data
  }

  @Test func listsItsKeysForSSH() throws {
    let authority = Curve25519.Signing.PrivateKey()
    let certificate = try UserCertificate(try SecureShellSignInTests.userCertificate(key, by: authority))
    let agent = try agent(certificate: certificate)
    defer {
      agent.stop()
      try? FileManager.default.removeItem(at: folder)
    }
    let listed = try run("/usr/bin/ssh-add", ["-L"])
    #expect(listed.status == 0)
    let lines = listed.output.split(separator: "\n")
    #expect(lines.count == 2)
    #expect(lines.first?.hasPrefix("ecdsa-sha2-nistp256-cert-v01@openssh.com ") == true)
    #expect(lines.last?.hasPrefix("ecdsa-sha2-nistp256 \(SecureShellSignInTests.publicBlob(key).base64EncodedString())") == true)
  }

  @Test func signsOnlyRequestsToSignIn() throws {
    let agent = try agent()
    defer {
      agent.stop()
      try? FileManager.default.removeItem(at: folder)
    }
    let blob = SecureShellSignInTests.publicBlob(key)
    for method in ["publickey", "publickey-hostbound-v00@openssh.com"] {
      let data = signingIn(blob, method: method)
      let answer = try ask(signRequest(blob, data))
      #expect(answer.first == 14)
      var reader = SSHReader(Data(answer.dropFirst()))
      #expect(try SSHHostKey.verify(blob, signature: try reader.string(), of: data, using: "ecdsa-sha2-nistp256"))
    }
    // Anything else: other data, another key, adding keys, and extensions.
    #expect(try ask(signRequest(blob, Data("sshsig data".utf8))) == Data([5]))
    #expect(try ask(signRequest(SecureShellSignInTests.publicBlob(P256.Signing.PrivateKey()), signingIn(blob))) == Data([5]))
    #expect(try ask(Data([17])) == Data([5]))
    #expect(try ask(Data([27]) + SecureShellSignInTests.blob([Data("session-bind@openssh.com".utf8)])) == Data([5]))
    // OpenSSH's own tool can't use it to sign files.
    let file = folder.appending(path: "note")
    try Data("note".utf8).write(to: file)
    let publicKey = folder.appending(path: "key.pub")
    try Data("ecdsa-sha2-nistp256 \(blob.base64EncodedString())\n".utf8).write(to: publicKey)
    #expect(try run("/usr/bin/ssh-keygen", ["-Y", "sign", "-n", "file", "-f", publicKey.path, file.path]).status != 0)
  }

  @Test func checksWhatsSignedStrictly() {
    let blob = SecureShellSignInTests.publicBlob(key)
    #expect(SSHAgent.isSigningIn(signingIn(blob), with: blob))
    #expect(!SSHAgent.isSigningIn(signingIn(blob) + Data([0]), with: blob))
    #expect(!SSHAgent.isSigningIn(signingIn(blob), with: SecureShellSignInTests.publicBlob(P256.Signing.PrivateKey())))
    #expect(!SSHAgent.isSigningIn(signingIn(blob, method: "password"), with: blob))
    #expect(!SSHAgent.isSigningIn(Data(), with: blob))
  }
}
#endif
