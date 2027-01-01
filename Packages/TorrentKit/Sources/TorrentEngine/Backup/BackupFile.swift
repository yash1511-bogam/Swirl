#if os(Android)
import Android
import Crypto
#elseif os(Linux)
import Crypto
import Glibc
#else
import CryptoKit
import Darwin
#endif
import Foundation
import Synchronization

/// What went wrong with a backup file.
public enum BackupError: Error, LocalizedError, Sendable, Equatable {
  case notABackup
  /// Made by a later version, in a way that this one can't read.
  case newerFormat
  case needsPassword
  case wrongPassword
  /// Something in it isn't what was written, or it ends too early. Nothing was taken from it.
  case damaged
  /// Its password would take more memory or time than a backup may, so it isn't tried.
  case tooDemanding
  /// Passwords only go into a backup that has a password of its own.
  case secretsNeedPassword
  case cancelled
  case io(String)

  public var errorDescription: String? {
    switch self {
    case .notABackup: String(localized: "This isn’t a Swirl backup.")
    case .newerFormat: String(localized: "This backup was made by a newer version of Swirl. Update Swirl to open it.")
    case .needsPassword: String(localized: "This backup is protected with a password.")
    case .wrongPassword: String(localized: "The password isn’t right.")
    case .damaged: String(localized: "This backup is damaged, so nothing was taken from it.")
    case .tooDemanding: String(localized: "This backup asks for more memory or time than Swirl gives a backup, so it isn’t opened.")
    case .secretsNeedPassword: String(localized: "Passwords only go into a backup that has a password of its own.")
    case .cancelled: String(localized: "Stopped before the end.")
    case .io(let why): String(localized: "Couldn’t read or write the backup: \(why)")
    }
  }
}

/// How hard a backup's password is to guess, as scrypt's cost (RFC 7914). It's written into the backup, so a later version
/// can ask for more and still open older ones.
public struct BackupKeyCost: Sendable, Codable, Hashable {
  public var logN: Int
  public var r: Int
  public var p: Int

  public init(logN: Int, r: Int, p: Int) {
    self.logN = logN
    self.r = r
    self.p = p
  }

  /// 64 MB of memory, twice: about a second on a phone, and as long for every guess of whoever doesn't know the password.
  public static let standard = BackupKeyCost(logN: 16, r: 8, p: 2)

  /// The bytes of memory it takes.
  public var memory: Int { (1 << min(max(logN, 0), 30)) * 128 * min(max(r, 0), 1 << 10) }

  /// What a backup may ask for. More would let a stranger's file take all the memory or hours of work.
  public var isAllowed: Bool {
    (10...20).contains(logN) && (1...16).contains(r) && (1...8).contains(p) && memory <= 256 << 20 && (1 << logN) * r * p <= 1 << 22
  }
}

/// Who made a backup, and when.
public struct BackupAbout: Sendable, Hashable {
  public var created: Date
  /// "macOS", "iOS", "iPadOS" or "Android".
  public var system: String
  public var appVersion: String?
  public var isEncrypted: Bool

  public init(created: Date = .now, system: String, appVersion: String?, isEncrypted: Bool = false) {
    self.created = created
    self.system = system
    self.appVersion = appVersion
    self.isEncrypted = isEncrypted
  }
}

/// One part of a backup, in the order it was written.
public struct BackupEntry: Sendable, Hashable {
  public enum Kind: UInt8, Sendable {
    /// What's in it, before anything else.
    case manifest = 1
    /// Something of the app's: its settings, feeds, or secrets.
    case section = 2
    /// A transfer's state, named by its ID.
    case transfer = 3
    /// The torrent file of the transfer before it.
    case torrent = 4
    /// The info dictionary of the transfer before it, when there's no torrent file.
    case info = 5
    /// Something else of the library, such as the totals of everything moved.
    case value = 6
    /// The last one, which says how many came before it.
    case end = 0x7F
  }

  /// Nil for a kind that a later version added, which is left out.
  public var kind: Kind?
  public var name: String
  public var data: Data

  public init(_ kind: Kind?, name: String, data: Data) {
    self.kind = kind
    self.name = name
    self.data = data
  }
}

/// A backup file: a small head that anyone can read, then everything else in chunks of at most 1 MB.
///
/// ```
/// "SWIRLBAK" · length of the head (4 bytes) · head (JSON) · chunk · chunk · …
/// chunk = length (4 bytes, the top bit set for the last one) · content · 16-byte tag (or 32-byte hash)
/// ```
///
/// With a password, the key comes from scrypt (`BackupKeyCost`, with its salt in the head), and every chunk is sealed with
/// AES-256-GCM: its nonce is the head's eight random bytes and the chunk's number, and it authenticates the head and whether
/// it's the last one, so chunks can't be swapped, left out or cut off. The head also has a short check of the key, which
/// tells a wrong password from a damaged file. Without a password every chunk ends in a SHA-256 hash of the same, which
/// finds damage, but anyone could make such a file.
///
/// The content is a series of entries: kind (1 byte) · length of the name (2 bytes) · name · length of the data (4 bytes) ·
/// data. Kinds that a later version adds are left out by this one.
enum BackupFormat {
  static let magic = Data("SWIRLBAK".utf8)
  /// The version this one writes and reads.
  static let version = 1
  static let chunkSize = 1 << 20
  static let maximumHead = 64 << 10
  static let maximumName = 4 << 10
  /// As large as a torrent file may be, with room for the app's own parts.
  static let maximumEntry = 96 << 20
  static let maximumEntries = 2_000_000
  static let checkLabel = Data("Swirl backup key".utf8)

  struct Head: Codable {
    var format: Int
    var created: Double
    var system: String
    var app: String?
    var lock: Lock?
  }

  struct Lock: Codable {
    var kdf: String
    var logN: Int
    var r: Int
    var p: Int
    var salt: Data
    var nonce: Data
    var check: Data
  }

  /// The key for the chunks, and the check of it that's in the head.
  static func keys(_ password: String, salt: Data, cost: BackupKeyCost) -> (key: Data, check: Data) {
    // The same password typed on another keyboard can come in another Unicode form.
    let bytes = Data(password.precomposedStringWithCanonicalMapping.utf8)
    let derived = Scrypt.derive(password: bytes, salt: salt, logN: cost.logN, r: cost.r, p: cost.p, length: 64)
    let check = Data(HMAC<SHA256>.authenticationCode(for: checkLabel, using: SymmetricKey(data: derived.suffix(32))))
    return (Data(derived.prefix(32)), Data(check.prefix(16)))
  }

  static func nonce(_ prefix: Data, _ index: UInt32) throws -> AES.GCM.Nonce {
    try AES.GCM.Nonce(data: prefix + withUnsafeBytes(of: index.bigEndian) { Data($0) })
  }

  /// What authenticates a chunk besides its content.
  static func context(_ head: Data, _ isLast: Bool) -> Data { head + Data([isLast ? 1 : 0]) }

  /// Takes as long wherever two checks differ, so the time it takes tells nothing about the key.
  static func same(_ a: Data, _ b: Data) -> Bool {
    guard a.count == b.count else { return false }
    return zip(a, b).reduce(UInt8(0)) { $0 | ($1.0 ^ $1.1) } == 0
  }

  static func digest(_ head: Data, _ index: UInt32, _ isLast: Bool, _ content: Data) -> Data {
    var hasher = SHA256()
    hasher.update(data: head)
    hasher.update(data: withUnsafeBytes(of: index.bigEndian) { Data($0) })
    hasher.update(data: Data([isLast ? 1 : 0]))
    hasher.update(data: content)
    return Data(hasher.finalize())
  }

  static func uint32(_ value: Int) -> Data { withUnsafeBytes(of: UInt32(truncatingIfNeeded: value).bigEndian) { Data($0) } }
  static func uint16(_ value: Int) -> Data { withUnsafeBytes(of: UInt16(truncatingIfNeeded: value).bigEndian) { Data($0) } }

  /// The four bytes at `offset` from the start of `data`, as a number.
  static func readUInt32(_ data: Data, at offset: Int) -> Int {
    let start = data.startIndex + offset
    return data[start..<start + 4].reduce(0) { $0 << 8 | Int($1) }
  }
}

/// Writes a backup entry by entry, into a file next to its place that only gets its name once it's complete.
///
/// It can be used from any task. Writing happens on the caller's thread, so callers do it off their actor.
public final class BackupWriter: Sendable {
  private struct State {
    var handle: FileHandle?
    var buffer = Data()
    var chunk: UInt32 = 0
    var entries = 0
    var isClosed = false
  }

  private let state: Mutex<State>
  private let key: Data?
  private let nonce: Data
  private let head: Data
  private let temporary: URL
  private let destination: URL
  public let isEncrypted: Bool

  /// Works out the key first when there's a password, which takes a moment.
  public init(at destination: URL, about: BackupAbout, password: String?, cost: BackupKeyCost = .standard) throws {
    guard cost.isAllowed else { throw BackupError.tooDemanding }
    self.destination = destination
    temporary = destination.deletingLastPathComponent().appending(path: ".\(destination.lastPathComponent).\(UUID().uuidString.prefix(8)).partial")
    var lock: BackupFormat.Lock?
    var key: Data?
    var nonce = Data()
    if let password, !password.isEmpty {
      let salt = Self.random(16)
      nonce = Self.random(8)
      let made = BackupFormat.keys(password, salt: salt, cost: cost)
      key = made.key
      lock = BackupFormat.Lock(kdf: "scrypt", logN: cost.logN, r: cost.r, p: cost.p, salt: salt, nonce: nonce, check: made.check)
    }
    self.key = key
    self.nonce = nonce
    isEncrypted = key != nil
    let headJSON = try JSONEncoder().encode(
      BackupFormat.Head(format: BackupFormat.version, created: about.created.timeIntervalSince1970, system: about.system, app: about.appVersion, lock: lock))
    let start = BackupFormat.magic + BackupFormat.uint32(headJSON.count) + headJSON
    head = Data(SHA256.hash(data: start))
    do {
      try FileManager.default.createDirectory(at: destination.deletingLastPathComponent(), withIntermediateDirectories: true)
      guard FileManager.default.createFile(atPath: temporary.path, contents: nil, attributes: [.posixPermissions: 0o600]) else {
        throw BackupError.io(String(localized: "The folder can’t be written to."))
      }
      let handle = try FileHandle(forWritingTo: temporary)
      try handle.write(contentsOf: start)
      state = Mutex(State(handle: handle))
    } catch let error as BackupError {
      throw error
    } catch {
      try? FileManager.default.removeItem(at: temporary)
      throw BackupError.io(error.localizedDescription)
    }
  }

  private static func random(_ count: Int) -> Data {
    var generator = SystemRandomNumberGenerator()
    return Data((0..<count).map { _ in UInt8.random(in: 0...255, using: &generator) })
  }

  /// Adds an entry. Secrets only go into a backup with a password.
  public func add(_ kind: BackupEntry.Kind, name: String, data: Data, isSecret: Bool = false) throws {
    if isSecret, !isEncrypted { throw BackupError.secretsNeedPassword }
    let nameBytes = Data(name.utf8)
    guard nameBytes.count <= BackupFormat.maximumName, data.count <= BackupFormat.maximumEntry else {
      throw BackupError.io(String(localized: "Something is too large for a backup."))
    }
    try state.withLock { state in
      guard !state.isClosed else { throw BackupError.cancelled }
      state.buffer.append(kind.rawValue)
      state.buffer.append(BackupFormat.uint16(nameBytes.count))
      state.buffer.append(nameBytes)
      state.buffer.append(BackupFormat.uint32(data.count))
      state.buffer.append(data)
      state.entries += 1
      try sealFullChunks(&state)
    }
  }

  /// Seals what fills whole chunks. What's left stays for the next entry, or the end.
  private func sealFullChunks(_ state: inout State) throws {
    var offset = state.buffer.startIndex
    while state.buffer.endIndex - offset > BackupFormat.chunkSize {
      let content = Data(state.buffer[offset..<offset + BackupFormat.chunkSize])
      try seal(content, isLast: false, &state)
      offset += BackupFormat.chunkSize
    }
    if offset > state.buffer.startIndex { state.buffer = Data(state.buffer[offset...]) }
  }

  private func seal(_ content: Data, isLast: Bool, _ state: inout State) throws {
    let sealed: Data
    if let key {
      let box = try AES.GCM.seal(
        content, using: SymmetricKey(data: key), nonce: BackupFormat.nonce(nonce, state.chunk), authenticating: BackupFormat.context(head, isLast))
      sealed = box.ciphertext + box.tag
    } else {
      sealed = content + BackupFormat.digest(head, state.chunk, isLast, content)
    }
    var length = UInt32(sealed.count)
    if isLast { length |= 0x8000_0000 }
    do {
      try state.handle?.write(contentsOf: withUnsafeBytes(of: length.bigEndian) { Data($0) } + sealed)
    } catch {
      throw BackupError.io(error.localizedDescription)
    }
    state.chunk += 1
  }

  /// Writes the end, makes sure it's on the disk, and gives the file its name. A file that was there with it is replaced.
  public func finish() throws {
    try state.withLock { state in
      guard !state.isClosed else { throw BackupError.cancelled }
      let end = try JSONEncoder().encode(["entries": state.entries])
      state.buffer.append(BackupEntry.Kind.end.rawValue)
      state.buffer.append(BackupFormat.uint16(0))
      state.buffer.append(BackupFormat.uint32(end.count))
      state.buffer.append(end)
      try sealFullChunks(&state)
      try seal(state.buffer, isLast: true, &state)
      state.buffer = Data()
      state.isClosed = true
      do {
        try state.handle?.synchronize()
        try state.handle?.close()
        state.handle = nil
      } catch {
        state.handle = nil
        try? FileManager.default.removeItem(at: temporary)
        throw BackupError.io(error.localizedDescription)
      }
    }
    guard rename(temporary.path, destination.path) == 0 else {
      let why = String(cString: strerror(errno))
      try? FileManager.default.removeItem(at: temporary)
      throw BackupError.io(why)
    }
  }

  /// Leaves nothing behind of a backup that won't be finished.
  public func discard() {
    let wasOpen = state.withLock { state -> Bool in
      let wasOpen = !state.isClosed
      try? state.handle?.close()
      state.handle = nil
      state.buffer = Data()
      state.isClosed = true
      return wasOpen
    }
    if wasOpen { try? FileManager.default.removeItem(at: temporary) }
  }

  deinit {
    discard()
  }
}

/// Opens a backup: reads its head, works out the key and checks it, and then reads it as often as needed.
public final class BackupReader: Sendable {
  public let about: BackupAbout
  public let url: URL
  private let key: Data?
  private let nonce: Data
  private let head: Data
  private let start: UInt64

  /// Works out the key when it has a password, which takes a moment.
  /// - Throws: `BackupError.needsPassword` without one, `.wrongPassword`, `.notABackup`, `.newerFormat`, `.tooDemanding`, `.damaged`.
  public init(url: URL, password: String?) throws {
    self.url = url
    let handle: FileHandle
    do { handle = try FileHandle(forReadingFrom: url) } catch { throw BackupError.io(error.localizedDescription) }
    defer { try? handle.close() }
    let first = (try? handle.read(upToCount: 12)) ?? Data()
    guard first.count == 12, first.prefix(8) == BackupFormat.magic else { throw BackupError.notABackup }
    let length = BackupFormat.readUInt32(first, at: 8)
    guard length > 0, length <= BackupFormat.maximumHead, let headJSON = try? handle.read(upToCount: length), headJSON.count == length,
      let decoded = try? JSONDecoder().decode(BackupFormat.Head.self, from: headJSON)
    else { throw BackupError.damaged }
    guard decoded.format <= BackupFormat.version else { throw BackupError.newerFormat }
    guard decoded.format >= 1, decoded.created.isFinite else { throw BackupError.damaged }
    head = Data(SHA256.hash(data: first + headJSON))
    start = UInt64(12 + length)
    if let lock = decoded.lock {
      guard lock.kdf == "scrypt" else { throw BackupError.newerFormat }
      let cost = BackupKeyCost(logN: lock.logN, r: lock.r, p: lock.p)
      guard cost.isAllowed else { throw BackupError.tooDemanding }
      guard (16...64).contains(lock.salt.count), lock.nonce.count == 8, lock.check.count == 16 else { throw BackupError.damaged }
      guard let password, !password.isEmpty else { throw BackupError.needsPassword }
      let made = BackupFormat.keys(password, salt: lock.salt, cost: cost)
      guard BackupFormat.same(made.check, lock.check) else { throw BackupError.wrongPassword }
      key = made.key
      nonce = lock.nonce
    } else {
      key = nil
      nonce = Data()
    }
    about = BackupAbout(
      created: Date(timeIntervalSince1970: decoded.created), system: String(decoded.system.prefix(40)),
      appVersion: decoded.app.map { String($0.prefix(40)) }, isEncrypted: decoded.lock != nil)
  }

  /// Reads it from the start. Every chunk is checked before anything of it is handed out.
  public func entries() throws -> BackupCursor {
    try BackupCursor(url: url, key: key, nonce: nonce, head: head, start: start)
  }

  /// Reads every entry once, in order. Throws when something is damaged, also after earlier entries were handed out.
  public func forEach(_ body: (BackupEntry) throws -> Void) throws {
    let cursor = try entries()
    while true {
      let batch = try cursor.next()
      if batch.isEmpty { return }
      for entry in batch { try body(entry) }
    }
  }
}

/// Reads a backup's entries in order, a few at a time.
public final class BackupCursor: Sendable {
  private struct State {
    var handle: FileHandle?
    var buffer = Data()
    /// Where the next entry starts in `buffer`.
    var offset = 0
    var chunk: UInt32 = 0
    var sawLast = false
    var entries = 0
    var isDone = false

    var available: Int { buffer.count - offset }
  }

  private let state: Mutex<State>
  private let key: Data?
  private let nonce: Data
  private let head: Data

  init(url: URL, key: Data?, nonce: Data, head: Data, start: UInt64) throws {
    self.key = key
    self.nonce = nonce
    self.head = head
    do {
      let handle = try FileHandle(forReadingFrom: url)
      try handle.seek(toOffset: start)
      state = Mutex(State(handle: handle))
    } catch {
      throw BackupError.io(error.localizedDescription)
    }
  }

  deinit {
    state.withLock { state in
      try? state.handle?.close()
      state.handle = nil
    }
  }

  /// The next entries, about `bytes` of them, or none once the end was reached and checked.
  public func next(upTo bytes: Int = 4 << 20) throws -> [BackupEntry] {
    try state.withLock { state in
      var batch: [BackupEntry] = []
      var size = 0
      // An empty batch means the end, so entries of kinds left out don't end it early.
      while !state.isDone, size < bytes || batch.isEmpty {
        let entry = try nextEntry(&state)
        size += entry.data.count + entry.name.utf8.count + 7
        if entry.kind == .end {
          guard let counts = try? JSONDecoder().decode([String: Int].self, from: entry.data), counts["entries"] == state.entries else {
            throw BackupError.damaged
          }
          // Nothing may follow the end.
          guard state.available == 0, state.sawLast else { throw BackupError.damaged }
          state.isDone = true
          try? state.handle?.close()
          state.handle = nil
          break
        }
        state.entries += 1
        guard state.entries <= BackupFormat.maximumEntries else { throw BackupError.damaged }
        if entry.kind != nil { batch.append(entry) }
      }
      return batch
    }
  }

  private func nextEntry(_ state: inout State) throws -> BackupEntry {
    try fill(7, &state)
    var base = state.buffer.startIndex + state.offset
    let nameLength = Int(state.buffer[base + 1]) << 8 | Int(state.buffer[base + 2])
    guard nameLength <= BackupFormat.maximumName else { throw BackupError.damaged }
    try fill(7 + nameLength, &state)
    base = state.buffer.startIndex + state.offset
    let dataLength = BackupFormat.readUInt32(state.buffer, at: state.offset + 3 + nameLength)
    guard dataLength <= BackupFormat.maximumEntry else { throw BackupError.damaged }
    try fill(7 + nameLength + dataLength, &state)
    base = state.buffer.startIndex + state.offset
    let raw = state.buffer[base]
    guard let name = String(data: state.buffer[(base + 3)..<(base + 3 + nameLength)], encoding: .utf8) else { throw BackupError.damaged }
    let data = Data(state.buffer[(base + 7 + nameLength)..<(base + 7 + nameLength + dataLength)])
    state.offset += 7 + nameLength + dataLength
    return BackupEntry(BackupEntry.Kind(rawValue: raw), name: name, data: data)
  }

  /// Reads chunks until `count` bytes wait to be taken. A file that ends before is damaged.
  private func fill(_ count: Int, _ state: inout State) throws {
    while state.available < count {
      guard !state.sawLast, let handle = state.handle else { throw BackupError.damaged }
      // What was taken already goes, so the buffer never holds more than the entry being read and one chunk.
      if state.offset > 0 {
        state.buffer = Data(state.buffer[(state.buffer.startIndex + state.offset)...])
        state.offset = 0
      }
      let prefix: Data
      do { prefix = try handle.read(upToCount: 4) ?? Data() } catch { throw BackupError.io(error.localizedDescription) }
      guard prefix.count == 4 else { throw BackupError.damaged }
      let raw = UInt32(BackupFormat.readUInt32(prefix, at: 0))
      let isLast = raw & 0x8000_0000 != 0
      let length = Int(raw & 0x7FFF_FFFF)
      let overhead = key == nil ? 32 : 16
      guard length >= overhead, length <= BackupFormat.chunkSize + overhead else { throw BackupError.damaged }
      let sealed: Data
      do { sealed = try handle.read(upToCount: length) ?? Data() } catch { throw BackupError.io(error.localizedDescription) }
      guard sealed.count == length else { throw BackupError.damaged }
      let content: Data
      if let key {
        do {
          let box = try AES.GCM.SealedBox(nonce: BackupFormat.nonce(nonce, state.chunk), ciphertext: sealed.prefix(length - 16), tag: sealed.suffix(16))
          content = try AES.GCM.open(box, using: SymmetricKey(data: key), authenticating: BackupFormat.context(head, isLast))
        } catch {
          throw BackupError.damaged
        }
      } else {
        let body = Data(sealed.prefix(length - 32))
        guard BackupFormat.digest(head, state.chunk, isLast, body) == Data(sealed.suffix(32)) else { throw BackupError.damaged }
        content = body
      }
      // Only the last chunk can be shorter than the others, so nobody can make the reader keep many small ones.
      guard isLast || content.count == BackupFormat.chunkSize else { throw BackupError.damaged }
      state.chunk += 1
      state.sawLast = isLast
      state.buffer.append(content)
      if isLast {
        // Anything after the last chunk isn't part of it.
        let extra = (try? handle.read(upToCount: 1)) ?? nil
        guard extra?.isEmpty ?? true else { throw BackupError.damaged }
      }
    }
  }
}
