#if os(Android) || os(Linux)
import Crypto
#else
import CryptoKit
#endif
import Foundation

/// Encrypts a file while it's sent, chunk by chunk, and hands what's encrypted to the service's own writer, which sends it
/// in parts, continues it later and checks what arrived as it always does.
///
/// Continuing works because a chunk always encrypts to the same bytes under the same nonce: the service's writer says how
/// much it has, the chunk that this ends in is encrypted again from its start, and only what's missing goes. A checkpoint
/// keeps the nonce for that, which isn't secret: it's in the file's header at the service anyway.
actor CryptWriter: CloudWriter {
  /// Encrypted chunks go on a few at a time. That, and one chunk that isn't full yet, is all that's kept here.
  static let batch = 4 * CryptCipher.chunkSize
  /// Counted for as long as the writer lives.
  static let staging = batch + CryptCipher.chunkSize + CryptCipher.chunkData

  private let inner: any CloudWriter
  private let cipher: CryptCipher
  private let nonce: [UInt8]
  private let path: String
  private let target: String
  private let drive: CryptDrive
  private let memory: WriterMemory
  private var room: Counted?
  /// Where the caller starts, which is the start of the chunk that the service's writer goes on in.
  let start: Int64
  nonisolated let memoryNeed: Int
  /// The number of the next chunk.
  private var chunk: UInt64
  /// What's there of the next chunk.
  private var pending = Data()
  /// Encrypted, and not handed on yet.
  private var out = Data()
  /// How much of the next encrypted chunk is at the service already.
  private var skip: Int
  private var written: Int64 = 0
  /// Of everything, when this writer saw all of it, for reading it back later.
  private var hash: SHA256?
  private var failure: (any Error)?
  private var isDone = false
  private(set) var receipt: CloudReceipt?

  private init(
    _ inner: any CloudWriter, cipher: CryptCipher, nonce: [UInt8], path: String, target: String, drive: CryptDrive, memory: WriterMemory,
    room: Counted?, sent: Int64
  ) {
    self.inner = inner
    self.cipher = cipher
    self.nonce = nonce
    self.path = path
    self.target = target
    self.drive = drive
    self.memory = memory
    self.room = room
    memoryNeed = inner.memoryNeed + Self.staging
    let header = Int64(CryptCipher.headerSize)
    if sent < header {
      start = 0
      chunk = 0
      skip = 0
      out = Data(CryptCipher.header(nonce: nonce).dropFirst(Int(max(sent, 0))))
    } else {
      chunk = UInt64((sent - header) / Int64(CryptCipher.chunkSize))
      skip = Int((sent - header) % Int64(CryptCipher.chunkSize))
      start = Int64(chunk) * Int64(CryptCipher.chunkData)
    }
    hash = start == 0 ? SHA256() : nil
  }

  static func make(
    _ inner: any CloudWriter, cipher: CryptCipher, nonce: [UInt8], path: String, target: String, drive: CryptDrive, memory: WriterMemory
  ) async throws -> CryptWriter {
    let room: Counted?
    do { room = try await memory.take(staging, waiting: true) } catch {
      await inner.cancel()
      throw error
    }
    let sent = await inner.start
    return CryptWriter(inner, cipher: cipher, nonce: nonce, path: path, target: target, drive: drive, memory: memory, room: room, sent: sent)
  }

  static func randomNonce() -> [UInt8] {
    var generator = SystemRandomNumberGenerator()
    return (0..<CryptCipher.nonceSize).map { _ in UInt8.random(in: .min ... .max, using: &generator) }
  }

  /// How much of the file is out, for so much of what's encrypted.
  static func plainBytes(ofSent sent: Int64) -> Int64 {
    let body = sent - Int64(CryptCipher.headerSize)
    guard body > 0 else { return 0 }
    let chunks = body / Int64(CryptCipher.chunkSize), rest = body % Int64(CryptCipher.chunkSize)
    return chunks * Int64(CryptCipher.chunkData) + max(0, rest - Int64(SecretBox.overhead))
  }

  /// Where the file has to start again, when this much of what's encrypted is at the service.
  static func restart(after sent: Int64) -> Int64 {
    let body = sent - Int64(CryptCipher.headerSize)
    guard body > 0 else { return 0 }
    return body / Int64(CryptCipher.chunkSize) * Int64(CryptCipher.chunkData)
  }

  // MARK: Writing

  func write(_ data: Data) async throws {
    try check()
    hash?.update(data: data)
    written += Int64(data.count)
    var offset = data.startIndex
    while offset < data.endIndex {
      let take = min(CryptCipher.chunkData - pending.count, data.endIndex - offset)
      pending.append(data[offset..<offset + take])
      offset += take
      if pending.count == CryptCipher.chunkData {
        try sealPending()
        if out.count >= Self.batch { try await send() }
      }
    }
    if !out.isEmpty { try await send() }
  }

  /// Encrypts what's there of the next chunk, and leaves out what the service has of it already.
  private func sealPending() throws {
    let before = out.count
    pending.withUnsafeBytes { cipher.seal($0, number: chunk, nonce: nonce, into: &out) }
    if skip > 0 {
      // The file is shorter now than what was sent of it before. It isn't the same file.
      guard skip <= out.count - before else { throw fail(CloudError.changedMeanwhile(CloudPath.name(path))) }
      out.removeSubrange(before..<before + skip)
      skip = 0
    }
    pending.removeAll(keepingCapacity: true)
    chunk += 1
  }

  private func send() async throws {
    let data = out
    out = Data()
    do { try await inner.write(data) } catch {
      let shown = await drive.plain(error)
      throw fail(shown)
    }
  }

  // MARK: Finishing

  func finish() async throws {
    try check()
    // The last chunk is shorter than the others, and an empty file is only its header.
    if !pending.isEmpty { try sealPending() }
    if !out.isEmpty { try await send() }
    do { try await inner.finish() } catch {
      let shown = await drive.plain(error)
      throw fail(shown)
    }
    isDone = true
    release()
    guard let arrived = await inner.receipt else { return }
    var place = path
    if arrived.path != target { place = try await settle(arrived) }
    receipt = CloudReceipt(
      path: place, size: CryptCipher.decryptedSize(arrived.size) ?? start + written, verification: arrived.verification,
      sha256: hash.map { Data($0.finalize()) })
  }

  /// The service gave the file another free name at the end, which isn't one that decrypts. It gets the encrypted form of
  /// a free name instead, or, where the service can't rename, it goes and starts again.
  private func settle(_ arrived: CloudReceipt) async throws -> String {
    if let known = await drive.plainPath(of: arrived.path, isFolder: false) { return known }
    let item = (try? await drive.inner.lookUp(arrived.path)) ?? CloudItem(path: arrived.path, isFolder: false, size: arrived.size)
    do {
      let free = try await drive.freeName(like: path)
      let name = try cipher.encryptedName(CloudPath.name(free), isFolder: false)
      _ = try await drive.inner.rename(item, to: name)
      return free
    } catch {
      try? await drive.inner.delete(item)
      throw CloudError.alreadyExists(CloudPath.name(path))
    }
  }

  func cancel() async {
    if isDone { return }
    isDone = true
    pending = Data()
    out = Data()
    await inner.cancel()
    release()
  }

  /// The service's writer's checkpoint, with where the file starts again and the nonce it needs for that.
  func checkpoint() async -> CloudCheckpoint? {
    guard var point = await inner.checkpoint() else { return nil }
    point.cipherOffset = point.offset
    point.cipherNonce = Data(nonce)
    point.offset = Self.restart(after: point.offset)
    return point
  }

  private func check() throws {
    if let failure { throw failure }
    guard !isDone else { throw CancellationError() }
  }

  /// After an error nothing more goes, and the memory goes back.
  private func fail(_ error: any Error) -> any Error {
    if failure == nil { failure = error }
    pending = Data()
    out = Data()
    release()
    return error
  }

  private func release() {
    room?.release()
    room = nil
    memory.close()
  }
}

extension CloudCheckpoint {
  /// The checkpoint of the service's own writer, inside one of an encrypted connection.
  var unwrapped: CloudCheckpoint {
    var point = self
    point.offset = cipherOffset ?? 0
    point.cipherOffset = nil
    point.cipherNonce = nil
    return point
  }
}
