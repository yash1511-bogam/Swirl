#if os(Android)
import Crypto
#else
import CryptoKit
#endif
import Foundation

/// The key of an SFTP server, which shows that it's the same one every time.
public struct ServerKey: Sendable, Equatable {
  public let host: String
  /// A line in OpenSSH's list of known servers.
  public let line: String

  /// How OpenSSH shows it, such as "SHA256:uNiVztksCsDhcc0u9e8BrFJkxA3SVBtgPYdFqpBOwpg".
  public var fingerprint: String {
    let key = line.split(separator: " ").last.flatMap { Data(base64Encoded: String($0)) } ?? Data()
    return "SHA256:" + Data(SHA256.hash(data: key)).base64EncodedString().trimmingCharacters(in: CharacterSet(charactersIn: "="))
  }
}

extension CloudAccount {
  /// Asks the server for its key, before anything about the person is sent.
  public func serverKey() async throws -> ServerKey {
    let text = self[.host], host = (text.contains("://") ? URL(string: text)?.host() : nil) ?? text.split(separator: "/").first.map(String.init) ?? text
    do { return ServerKey(host: host, line: try await SecureShell.key(of: self)) } catch CloudError.noEncryption {
      #if os(macOS)
      // An older server, which only macOS's own client gets along with.
      if let line = await scan(host) { return ServerKey(host: host, line: line) }
      #endif
      throw CloudError.noEncryption
    }
  }

  #if os(macOS)
  private func scan(_ host: String) async -> String? {
    guard !host.hasPrefix("-"), !host.isEmpty, !host.contains(where: \.isWhitespace) else { return nil }
    let port = Int(self[.port]) ?? URL(string: self[.host])?.port
    return await withCheckedContinuation { continuation in
      DispatchQueue.global(qos: .userInitiated).async {
        let process = Process(), output = Pipe()
        process.executableURL = URL(filePath: "/usr/bin/ssh-keyscan")
        process.arguments = ["-T", "15"] + (port.map { ["-p", "\($0)"] } ?? []) + [host]
        process.standardInput = FileHandle.nullDevice
        process.standardOutput = output
        process.standardError = FileHandle.nullDevice
        guard (try? process.run()) != nil else { return continuation.resume(returning: nil) }
        let text = String(decoding: output.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
        process.waitUntilExit()
        let lines = text.split(whereSeparator: \.isNewline).map(String.init).filter { !$0.hasPrefix("#") }
        continuation.resume(returning: ["ssh-ed25519", "ecdsa-", "ssh-rsa"].lazy.compactMap { kind in lines.first { $0.contains(" " + kind) } }.first)
      }
    }
  }
  #endif
}
