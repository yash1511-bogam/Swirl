import Foundation

/// What SSH keeps secret: keys, shared secrets and passwords on their way. They're overwritten with zeros once they're no
/// longer needed, so memory that's handed out again doesn't hold them, and they're compared in the same time whether they
/// match or not.
///
/// Swift copies values freely, so this reaches the copies Swirl owns: session keys live in CryptoKit's `SymmetricKey`, which
/// overwrites its own, and the buffers they're made from are overwritten here. A password as the person typed it, which the
/// saved connection keeps, and what the system's cryptography copies inside, are out of its reach.
enum Secrets {
  /// Zeros in place of the bytes, one at a time through the pointer, so the optimizer doesn't leave the writes out.
  @inline(never) static func wipe(_ buffer: UnsafeMutableRawBufferPointer) {
    guard let base = buffer.baseAddress else { return }
    for index in 0..<buffer.count { base.storeBytes(of: 0, toByteOffset: index, as: UInt8.self) }
  }

  /// Takes the same time for every pair of the same length, wherever they differ. Lengths aren't secret.
  @inline(never) static func isEqual(_ a: Data, _ b: Data) -> Bool {
    guard a.count == b.count else { return false }
    return a.withUnsafeBytes { a in
      b.withUnsafeBytes { b in
        var difference: UInt8 = 0
        for index in 0..<a.count { difference |= a[index] ^ b[index] }
        return difference == 0
      }
    }
  }

  /// Whether every byte is zero, in the same time for every value.
  @inline(never) static func isZero(_ bytes: UnsafeRawBufferPointer) -> Bool {
    var all: UInt8 = 0
    for byte in bytes { all |= byte }
    return all == 0
  }
}

extension Data {
  /// Overwrites the bytes with zeros where they are. A copy that shares them gets bytes of its own first, so it keeps them.
  mutating func wipe() {
    guard !isEmpty else { return }
    withUnsafeMutableBytes { Secrets.wipe($0) }
  }
}

extension Array where Element == UInt8 {
  mutating func wipe() { withUnsafeMutableBytes { Secrets.wipe($0) } }
}
