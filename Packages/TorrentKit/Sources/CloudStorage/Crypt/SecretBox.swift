import Foundation

/// NaCl's secretbox, XSalsa20 with Poly1305, as rclone seals each chunk of a file: the 16-byte tag first, then the message
/// encrypted. The first 32 bytes of the key stream are the Poly1305 key, and the message is encrypted with what follows.
enum SecretBox {
  static let overhead = Poly1305.tagSize
  static let keySize = 32
  static let nonceSize = 24

  /// The tag and the encrypted message, appended to `output`.
  static func seal(_ message: UnsafeRawBufferPointer, nonce: [UInt8], key: SalsaKey, into output: inout Data) {
    let start = output.count
    output.count += overhead + message.count
    output.withUnsafeMutableBytes { (all: UnsafeMutableRawBufferPointer) in
      let box = UnsafeMutableRawBufferPointer(rebasing: all[start...])
      let body = UnsafeMutableRawBufferPointer(rebasing: box[overhead...])
      if let base = message.baseAddress, !message.isEmpty { body.baseAddress?.copyMemory(from: base, byteCount: message.count) }
      let (subkey, words) = streamKey(key, nonce)
      var first = [UInt8](repeating: 0, count: 32)
      first.withUnsafeMutableBytes { Salsa20.salsa20($0, key: subkey, nonce: words) }
      Salsa20.salsa20(body, key: subkey, nonce: words, position: 32)
      let tag = Poly1305.tag(UnsafeRawBufferPointer(body), key: first)
      box.copyBytes(from: tag)
    }
  }

  /// The message, if the tag is right. Nil if anything was changed, or if it was sealed with another key or nonce.
  static func open(_ box: UnsafeRawBufferPointer, nonce: [UInt8], key: SalsaKey, into output: inout Data) -> Bool {
    guard box.count >= overhead else { return false }
    let body = UnsafeRawBufferPointer(rebasing: box[overhead...])
    let (subkey, words) = streamKey(key, nonce)
    var first = [UInt8](repeating: 0, count: 32)
    first.withUnsafeMutableBytes { Salsa20.salsa20($0, key: subkey, nonce: words) }
    // The tag is checked before anything is decrypted.
    guard Poly1305.same(Poly1305.tag(body, key: first), box[0..<overhead]) else { return false }
    let start = output.count
    output.count += body.count
    output.withUnsafeMutableBytes { (all: UnsafeMutableRawBufferPointer) in
      let plain = UnsafeMutableRawBufferPointer(rebasing: all[start...])
      if let base = body.baseAddress, !body.isEmpty { plain.baseAddress?.copyMemory(from: base, byteCount: body.count) }
      Salsa20.salsa20(plain, key: subkey, nonce: words, position: 32)
    }
    return true
  }

  static func seal(_ message: Data, nonce: [UInt8], key: SalsaKey) -> Data {
    var output = Data()
    message.withUnsafeBytes { seal($0, nonce: nonce, key: key, into: &output) }
    return output
  }

  static func open(_ box: Data, nonce: [UInt8], key: SalsaKey) -> Data? {
    var output = Data()
    let isOpen = box.withUnsafeBytes { open($0, nonce: nonce, key: key, into: &output) }
    return isOpen ? output : nil
  }

  /// XSalsa20's subkey and the rest of the nonce, which Salsa20 then takes.
  private static func streamKey(_ key: SalsaKey, _ nonce: [UInt8]) -> (SalsaKey, (UInt32, UInt32)) {
    precondition(nonce.count == nonceSize, "A secretbox nonce has 24 bytes")
    let subkey = Salsa20.hsalsa20(key: key, input: Array(nonce[0..<16]))
    let words = SalsaKey.words(Array(nonce[16..<24]))
    return (subkey, (words[0], words[1]))
  }
}
