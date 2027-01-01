import Foundation
import Synchronization

/// The bytes of one connection, enciphered once Message Stream Encryption chose RC4.
///
/// Reading belongs to the connection's reading thread alone, so it needs no lock. Writing can come from both threads, and
/// enciphering and sending happen together under one lock, because RC4's bytes are only right in the order they were made.
final class PeerStream: @unchecked Sendable {
  let socket: Socket
  private var readCipher: SwarmRC4?
  private var buffer = [UInt8](repeating: 0, count: 1 << 18)
  private var start = 0
  private var end = 0
  private let writeCipher = Mutex<SwarmRC4?>(nil)

  init(socket: Socket) { self.socket = socket }

  /// Exactly `count` bytes, deciphered, or nil once the connection ended, broke or went quiet for too long.
  func read(exactly count: Int) -> [UInt8]? {
    guard count > 0 else { return [] }
    guard count <= Wire.maximumLength + 64 else { return nil }
    if count > buffer.count - start {
      // Move what's waiting to the front, and make room if the message is larger than the buffer.
      if start > 0 {
        buffer.withUnsafeMutableBytes { raw in
          raw.baseAddress!.copyMemory(from: raw.baseAddress! + start, byteCount: end - start)
        }
        end -= start
        start = 0
      }
      if count > buffer.count { buffer += [UInt8](repeating: 0, count: count - buffer.count) }
    }
    while end - start < count {
      let received = buffer.withUnsafeMutableBytes { raw in socket.receive(into: UnsafeMutableRawBufferPointer(rebasing: raw[end...])) }
      guard received > 0 else { return nil }
      end += received
    }
    var bytes = Array(buffer[start..<(start + count)])
    start += count
    if start == end {
      start = 0
      end = 0
    }
    if readCipher != nil { bytes.withUnsafeMutableBytes { readCipher!.process($0) } }
    return bytes
  }

  /// Sends bytes, enciphered if the connection is.
  func write(_ bytes: [UInt8]) -> Bool {
    var copy = bytes
    return copy.withUnsafeMutableBytes { write(inPlace: $0) }
  }

  /// Sends bytes from a buffer that may be changed: enciphering happens in place, without a copy.
  func write(inPlace bytes: UnsafeMutableRawBufferPointer) -> Bool {
    writeCipher.withLock { cipher in
      if cipher != nil { cipher!.process(bytes) }
      return socket.send(UnsafeRawBufferPointer(bytes))
    }
  }

  /// From now on everything is enciphered. Only during the handshake, before the writing thread starts.
  func startCiphers(read: SwarmRC4, write: SwarmRC4) {
    readCipher = read
    writeCipher.withLock { $0 = write }
  }

  var isEncrypted: Bool { readCipher != nil }

  func close() { socket.close() }
}
