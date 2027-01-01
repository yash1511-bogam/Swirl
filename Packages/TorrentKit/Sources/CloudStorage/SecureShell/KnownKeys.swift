#if os(Android) || os(Linux)
import Crypto
#else
import CryptoKit
#endif
import Foundation
import Synchronization

/// The keys an SFTP server is known by, as `CloudAccount.hostKey` keeps them: lines of OpenSSH's list of known servers
/// (known_hosts), one for each key. Connections from before have one line, and macOS's ssh reads and writes the same.
struct KnownKeys: Equatable, Sendable {
  /// The keys as SSH sends them, each with its kind first.
  private(set) var keys: [Data]

  init(keys: [Data]) { self.keys = keys }

  /// Lines that don't read as a key, and those with a marker such as "@revoked", are left out.
  init(_ text: String?) {
    var keys: [Data] = []
    for line in (text ?? "").split(whereSeparator: \.isNewline) {
      let fields = line.split(whereSeparator: { $0 == " " || $0 == "\t" })
      guard fields.count >= 3, !fields[0].hasPrefix("#"), !fields[0].hasPrefix("@"), let key = Data(base64Encoded: String(fields[2])),
        SSHHostKey.type(of: key) == String(fields[1]), !keys.contains(key)
      else { continue }
      keys.append(key)
    }
    self.keys = keys
  }

  var isEmpty: Bool { keys.isEmpty }
  func contains(_ key: Data) -> Bool { keys.contains(key) }
  /// The kinds of keys, such as "ssh-ed25519".
  var types: Set<String> { Set(keys.compactMap(SSHHostKey.type)) }

  /// The lines, with the server's name the way OpenSSH writes it.
  func text(host: String, port: UInt16) -> String { keys.map { Self.line($0, host: host, port: port) }.joined(separator: "\n") }

  static func line(_ key: Data, host: String, port: UInt16) -> String {
    "\(port == 22 ? host : "[\(host)]:\(port)") \(SSHHostKey.type(of: key) ?? "") \(key.base64EncodedString())"
  }
}

/// Keys that SFTP servers proved after signing in, which their saved connections should keep from then on: OpenSSH announces
/// all of a server's keys (hostkeys-00@openssh.com), so one that's added before the old one goes away is known when it comes.
/// Phones learn them in `SecureShell`, a Mac's ssh with UpdateHostKeys. `CloudStore` saves them.
public final class LearnedServerKeys: Sendable {
  public static let shared = LearnedServerKeys()

  /// What a connection learned.
  public struct Entry: Sendable, Equatable {
    public let account: UUID
    /// The keys the connection started with. What it learned only counts while the connection is still saved with them.
    public let basis: String?
    public let lines: String
  }

  private struct State {
    var entries: [UUID: Entry] = [:]
    var onChange: (@Sendable () -> Void)?
  }
  private let state = Mutex(State())

  init() {}

  func record(_ lines: String, for account: UUID, basis: String?) {
    guard lines != basis, !lines.isEmpty else { return }
    let handler = state.withLock { state in
      state.entries[account] = Entry(account: account, basis: basis, lines: lines)
      return state.onChange
    }
    handler?()
  }

  /// Everything learned since the last time, which is then forgotten here.
  public func take() -> [Entry] {
    state.withLock { state in
      defer { state.entries = [:] }
      return Array(state.entries.values)
    }
  }

  /// Called whenever there's something new to take.
  public func onChange(_ handler: @escaping @Sendable () -> Void) { state.withLock { $0.onChange = handler } }
}

/// A fingerprint as someone types or pastes it, to compare with a key's.
enum TypedFingerprint: Equatable {
  /// SHA-256, which OpenSSH shows in base64 after "SHA256:", and some devices in hexadecimal.
  case sha256(Data)
  /// The older MD5 form, 16 pairs of hexadecimal digits, which some devices still show.
  case md5(Data)

  /// The fingerprint in `text`, which may be a whole line such as ssh-keygen -l prints it. Nil if there's none.
  init?(_ text: String) {
    let text = text.trimmingCharacters(in: .whitespacesAndNewlines)
    func after(_ name: String) -> String? {
      guard let range = text.range(of: name, options: .caseInsensitive) else { return nil }
      return String(text[range.upperBound...].prefix { $0.isASCII && ($0.isLetter || $0.isNumber || "+/=:".contains($0)) })
    }
    if let value = after("SHA256:") {
      if let bytes = Self.hex(value), bytes.count == 32 {
        self = .sha256(bytes)
      } else if let bytes = Self.base64(value), bytes.count == 32 {
        self = .sha256(bytes)
      } else {
        return nil
      }
    } else if let value = after("MD5:") {
      guard let bytes = Self.hex(value), bytes.count == 16 else { return nil }
      self = .md5(bytes)
    } else if let bytes = Self.hex(text), bytes.count == 32 || bytes.count == 16 {
      self = bytes.count == 32 ? .sha256(bytes) : .md5(bytes)
    } else if let bytes = Self.base64(text), bytes.count == 32 {
      self = .sha256(bytes)
    } else {
      return nil
    }
  }

  /// Digits in pairs, with or without colons or spaces between them.
  private static func hex(_ text: String) -> Data? {
    let digits = Array(text.filter { $0 != ":" && $0 != " " })
    guard !digits.isEmpty, digits.count % 2 == 0 else { return nil }
    var bytes = Data(capacity: digits.count / 2)
    for index in stride(from: 0, to: digits.count, by: 2) {
      guard let high = digits[index].hexDigitValue, let low = digits[index + 1].hexDigitValue else { return nil }
      bytes.append(UInt8(high << 4 | low))
    }
    return bytes
  }

  /// Base64 without its "=" at the end, the way OpenSSH shows it, or with it.
  private static func base64(_ text: String) -> Data? {
    let bare = text.trimmingCharacters(in: CharacterSet(charactersIn: "="))
    guard !bare.isEmpty, bare.allSatisfy({ $0.isASCII && ($0.isLetter || $0.isNumber || $0 == "+" || $0 == "/") }) else { return nil }
    return Data(base64Encoded: bare + String(repeating: "=", count: (4 - bare.count % 4) % 4))
  }

  func matches(_ key: Data) -> Bool {
    switch self {
    case .sha256(let value): value == Data(SHA256.hash(data: key))
    case .md5(let value): value == Data(Insecure.MD5.hash(data: key))
    }
  }
}
