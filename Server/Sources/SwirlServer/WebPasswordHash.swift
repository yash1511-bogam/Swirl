import CloudStorage
import Foundation
import ServerWeb
import Synchronization

/// The web page's passwords as the server keeps them (Docs/REMOTE.md, "Signing in"): scrypt with N = 2^15, r = 8 and p = 1, 16
/// bytes of salt and 32 bytes out, the way backups use it. One check takes 32 MB for a moment, so they run one after another on a
/// queue of their own, which never holds up other work, and at most 16 wait.
enum WebPasswordHash {
  static let logN = 15
  static let r = 8
  static let p = 1

  struct Made: Sendable {
    let salt: Data
    let hash: Data
  }

  private static let queue = DispatchQueue(label: "Swirl.web.passwords", qos: .utility)
  private static let waiting = Mutex(0)
  /// For a name that nobody has, so that it takes as long as one that somebody has: a salt, and a secret to check a code with.
  private static let nobody = Data(repeating: 0x5A, count: 16)
  static let nobodysCode = Data(repeating: 0xA5, count: TOTP.secretLength)

  /// A new password's salt and hash, or nil while too many wait.
  static func make(_ password: String) async -> Made? {
    let salt = WebRandom.bytes(16)
    guard let hash = await derive(password, salt: salt, logN: logN, r: r, p: p), !hash.isEmpty else { return nil }
    return Made(salt: salt, hash: hash)
  }

  /// Whether a password is the one of a sign-in, compared in constant time; nil while too many wait. Without a sign-in, the
  /// same work is done with a salt of nobody's.
  static func check(_ password: String, against signIn: WebSignIns.PasswordSignIn?) async -> Bool? {
    guard let signIn else {
      guard await derive(password, salt: nobody, logN: logN, r: r, p: p) != nil else { return nil }
      return false
    }
    guard let derived = await derive(password, salt: signIn.salt, logN: signIn.logN, r: signIn.r, p: signIn.p) else { return nil }
    return !derived.isEmpty && WebRandom.isEqual(Array(derived), Array(signIn.hash))
  }

  /// scrypt on the queue: nil while 16 wait already, and nothing for costs that a damaged file names.
  private static func derive(_ password: String, salt: Data, logN: Int, r: Int, p: Int) async -> Data? {
    guard (1...20).contains(logN), (1...32).contains(r), (1...4).contains(p) else { return Data() }
    let isAdmitted = waiting.withLock { count -> Bool in
      guard count < 16 else { return false }
      count += 1
      return true
    }
    guard isAdmitted else { return nil }
    return await withCheckedContinuation { (continuation: CheckedContinuation<Data?, Never>) in
      queue.async {
        let derived = try? Scrypt.derive(password: Array(password.utf8), salt: Array(salt), cost: 1 << logN, blockSize: r, parallelism: p, length: 32)
        waiting.withLock { $0 -= 1 }
        continuation.resume(returning: derived.map { Data($0) } ?? Data())
      }
    }
  }
}
