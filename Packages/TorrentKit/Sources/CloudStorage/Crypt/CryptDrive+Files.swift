import Foundation

extension CryptDrive {
  // MARK: Reading

  /// Reads the chunks that hold the range, and only those, so that playing and seeking fetch as little as without
  /// encryption. The file's nonce is read once, from its header.
  public func read(_ item: CloudItem, range: Range<Int64>) async throws -> Data { try await readVersioned(item, range: range).data }

  /// With the version the service said of the encrypted file, but not its size, which is the encrypted one.
  public func readVersioned(_ item: CloudItem, range: Range<Int64>) async throws -> CloudBytes {
    let cipher = try await self.cipher()
    var item = item
    if item.size == nil, !item.isFolder { item = try await lookUp(item.path) }
    // A size that no encrypted file can have, such as one near the largest number, which a service may say, can't be read.
    guard let size = item.size, CryptCipher.encryptedSize(size) < .max else { throw CloudError.damaged(item.name) }
    let lower = max(range.lowerBound, 0), upper = min(range.upperBound, size)
    guard lower < upper else { return CloudBytes(data: Data()) }
    let source = try await innerItem(item)
    let chunkData = Int64(CryptCipher.chunkData)
    let first = lower / chunkData, last = (upper - 1) / chunkData
    // Counted from the start of the last chunk, which is inside the file, so that the end can't overflow either.
    let end = CryptCipher.chunkOffset(last) + min(Int64(CryptCipher.chunkSize), CryptCipher.encryptedSize(size) - CryptCipher.chunkOffset(last))
    let key = nonceKey(source)
    for attempt in 0..<2 {
      let remembered = attempt == 0 ? nonces(key) : nil
      var nonce = remembered
      let sealed: Data
      let version: CloudVersion?
      if nonce == nil, first == 0 {
        // The header and the first chunks in one go.
        let data = try await fetch(0..<end, of: source, item)
        nonce = CryptCipher.nonce(fromHeader: data.data)
        sealed = Data(data.data.dropFirst(CryptCipher.headerSize))
        version = data.version
      } else {
        if nonce == nil { nonce = CryptCipher.nonce(fromHeader: try await fetch(0..<Int64(CryptCipher.headerSize), of: source, item).data) }
        let data = try await fetch(CryptCipher.chunkOffset(first)..<end, of: source, item)
        sealed = data.data
        version = data.version
      }
      guard let nonce else { throw CloudError.damaged(item.name) }
      if remembered == nil { remember(nonce, key) }
      if let plain = Self.open(sealed, from: UInt64(first), nonce: nonce, with: cipher) {
        let skip = Int(lower - first * chunkData)
        guard plain.count >= skip + Int(upper - lower) else { throw CloudError.damaged(item.name) }
        return CloudBytes(data: plain.subdata(in: skip..<skip + Int(upper - lower)), version: version.map { CloudVersion(tag: $0.tag, modified: $0.modified) })
      }
      // A file that was replaced since its header was read has another nonce: once more with its new header.
      forgetNonce(key)
      if remembered == nil { break }
    }
    throw CloudError.damaged(item.name)
  }

  private static func open(_ sealed: Data, from first: UInt64, nonce: [UInt8], with cipher: CryptCipher) -> Data? {
    var plain = Data()
    plain.reserveCapacity(sealed.count)
    let isWhole = sealed.withUnsafeBytes { bytes in
      var offset = 0, number = first
      while offset < bytes.count {
        let end = min(offset + CryptCipher.chunkSize, bytes.count)
        guard cipher.open(UnsafeRawBufferPointer(rebasing: bytes[offset..<end]), number: number, nonce: nonce, into: &plain) else { return false }
        offset = end
        number += 1
      }
      return true
    }
    return isWhole ? plain : nil
  }

  private func fetch(_ range: Range<Int64>, of source: CloudItem, _ item: CloudItem) async throws -> CloudBytes {
    do { return try await CloudFileReader.exactlyVersioned(range, of: source, on: inner) } catch CloudError.changedMeanwhile {
      throw CloudError.changedMeanwhile(item.name)
    } catch {
      throw await plain(error)
    }
  }

  // MARK: Writing

  /// Encrypts as it goes. The service's writer compares what it sent, which is what's encrypted: whatever it says it could
  /// check, it checked of exactly those bytes, so that holds for the file too.
  public func write(
    to path: String, size: Int64?, resuming checkpoint: CloudCheckpoint?, progress: @escaping @Sendable (Int64) -> Void
  ) async throws -> any CloudWriter {
    let cipher = try await self.cipher()
    let target = try await place(path, isFolder: false)
    // An upload that began without encryption can't go on with it.
    let resumed = checkpoint.flatMap { point in point.cipherNonce.map { (Array($0), point.unwrapped) } }
    let nonce = resumed?.0 ?? CryptWriter.randomNonce()
    guard nonce.count == CryptCipher.nonceSize else { throw CloudError.damaged(CloudPath.name(path)) }
    let memory = try await WriterMemory.open(need: CryptWriter.staging)
    do {
      let writer = try await inner.write(to: target, size: size.map(CryptCipher.encryptedSize), resuming: resumed?.1) { sent in
        progress(CryptWriter.plainBytes(ofSent: sent))
      }
      return try await CryptWriter.make(writer, cipher: cipher, nonce: nonce, path: path, target: target, drive: self, memory: memory)
    } catch {
      memory.close()
      throw await plain(error)
    }
  }

  // MARK: Folders and files

  public func createFolder(_ path: String) async throws {
    let target = try await place(path, isFolder: true)
    do { try await inner.createFolder(target) } catch CloudError.notFound where !base.isEmpty {
      // The folder for encrypted files isn't there yet.
      try await makeBase()
      try await mapped { try await inner.createFolder(target) }
    } catch {
      throw await plain(error)
    }
  }

  private func makeBase() async throws {
    var folder = ""
    for name in base.split(separator: "/") {
      folder = CloudPath.join(folder, String(name))
      if let there = try? await inner.list(CloudPath.parent(folder)), there.contains(where: { $0.isFolder && $0.path == folder }) { continue }
      do { try await inner.createFolder(folder) } catch CloudError.alreadyExists {}
    }
  }

  public func delete(_ item: CloudItem) async throws {
    let source = try await innerItem(item)
    try await mapped { try await inner.delete(source) }
    forget(item.path)
  }

  public func rename(_ item: CloudItem, to name: String) async throws -> CloudItem {
    guard let path = try renamedPath(item, to: name) else { return item }
    let cipher = try await self.cipher()
    let encrypted: String
    do { encrypted = try cipher.encryptedName(name, isFolder: item.isFolder) } catch { throw CryptError.nameTooLong(name) }
    guard CloudPath.isValidName(encrypted) else { throw CryptError.nameTooLong(name) }
    let source = try await innerItem(item)
    let moved = try await mapped { try await inner.rename(source, to: encrypted) }
    forget(item.path)
    return CloudItem(path: path, isFolder: item.isFolder, size: item.size, modified: moved.modified ?? item.modified, remoteID: moved.remoteID)
  }

  public func move(_ item: CloudItem, to folder: String) async throws -> CloudItem {
    guard let path = try movedPath(item, into: folder) else { return item }
    let source = try await innerItem(item), target = try await place(folder, isFolder: true)
    let moved = try await mapped { try await inner.move(source, to: target) }
    forget(item.path)
    await settle(path, at: moved.path, isFolder: item.isFolder)
    return CloudItem(path: path, isFolder: item.isFolder, size: item.size, modified: moved.modified ?? item.modified, remoteID: moved.remoteID)
  }

  public func copy(_ item: CloudItem, to folder: String) async throws -> CloudItem {
    let path = try copiedPath(item, into: folder)
    let source = try await innerItem(item), target = try await place(folder, isFolder: true)
    let copied = try await mapped { try await inner.copy(source, to: target) }
    await settle(path, at: copied.path, isFolder: item.isFolder)
    return CloudItem(path: path, isFolder: item.isFolder, size: item.size, modified: copied.modified, remoteID: copied.remoteID)
  }

  /// Remembers where an item ended up at the service, if that isn't where its name would put it.
  private func settle(_ path: String, at innerPath: String, isFolder: Bool) async {
    forget(path)
    guard let expected = try? await place(path, isFolder: isFolder), expected != innerPath else { return }
    remember([path: innerPath])
  }

  public func space() async throws -> CloudSpace { try await mapped { try await inner.space() } }

  /// The service can't search names it only has encrypted, so the folders are walked through here.
  public func search(_ text: String, in folder: String) async throws -> [CloudItem] { try await searchByWalking(text, in: folder) }

  /// What the service can do with files whose names it can't read. Links aren't among them: they'd lead to encrypted bytes.
  public var capabilities: CloudCapabilities { inner.capabilities.intersection([.rename, .move, .copy, .space, .trash]).union(.search) }

  public var linkLifetimes: [CloudLinkLifetime] { [] }

  public func close() async { await inner.close() }

  // MARK: Checking the keys

  /// Makes sure that what's in the folder for encrypted files opens with these passwords and settings, so that a mistyped
  /// password doesn't show an empty folder and start a second set of files beside the first. It opens the first chunk of
  /// one file, looking through at most 20 folders for one.
  /// - Throws: `CryptError.wrongPassword` if names that look encrypted don't decrypt, or a file doesn't open.
  public func checkKeys() async throws {
    let cipher = try await self.cipher()
    var waiting = [base], index = 0, known = 0, foreign = 0
    while index < waiting.count, index < 20 {
      try Task.checkCancellation()
      let folder = waiting[index]
      index += 1
      let items: [CloudItem]
      do { items = try await inner.list(folder) } catch CloudError.notFound { continue }
      for item in items {
        guard let plain = cipher.decryptedName(item.name, isFolder: item.isFolder) else {
          if Self.looksEncrypted(item.name, with: cipher) { foreign += 1 }
          continue
        }
        known += 1
        if item.isFolder {
          waiting.append(item.path)
          continue
        }
        guard CloudPath.isValidName(plain), let size = item.size, size > Int64(CryptCipher.headerSize) else { continue }
        let data = try await mapped { try await CloudFileReader.exactly(0..<min(size, CryptCipher.chunkOffset(1)), of: item, on: inner) }
        guard let nonce = CryptCipher.nonce(fromHeader: data), CryptCipher.decryptedSize(size) != nil else { throw CryptError.wrongPassword }
        var opened = Data()
        let isOpen = data.dropFirst(CryptCipher.headerSize).withUnsafeBytes { cipher.open($0, number: 0, nonce: nonce, into: &opened) }
        guard isOpen else { throw CryptError.wrongPassword }
        return
      }
    }
    if known == 0, foreign > 0 { throw CryptError.wrongPassword }
  }

  /// Whether a name has the shape that these settings give names, without decrypting.
  private static func looksEncrypted(_ name: String, with cipher: CryptCipher) -> Bool {
    switch cipher.names {
    case .standard:
      let bytes = cipher.encoding == .base32 ? NameEncoding.fromBase32(name) : NameEncoding.fromBase64(name)
      return bytes.map { !$0.isEmpty && $0.count.isMultiple(of: 16) } ?? false
    case .obfuscate:
      let digits = name.utf8.prefix { (0x30...0x39).contains($0) }
      return (1...3).contains(digits.count) && name.utf8.dropFirst(digits.count).first == 0x2E
    case .off: return name.hasSuffix(CryptCipher.suffix)
    }
  }

  // MARK: Errors and nonces

  /// The service's errors name what it has, which is encrypted. They name what it was instead.
  func plain(_ error: any Error) async -> any Error {
    guard let error = error as? CloudError, let cipher = try? await self.cipher() else { return error }
    func name(_ text: String) -> String {
      cipher.decryptedName(text, isFolder: false) ?? cipher.decryptedName(text, isFolder: true) ?? text
    }
    return switch error {
    case .notFound(let text): CloudError.notFound(name(text))
    case .alreadyExists(let text): CloudError.alreadyExists(name(text))
    case .unclearFile(let text): CloudError.unclearFile(name(text))
    case .damaged(let text): CloudError.damaged(name(text))
    case .changedMeanwhile(let text): CloudError.changedMeanwhile(name(text))
    default: error
    }
  }

  func mapped<Result: Sendable>(_ work: () async throws -> Result) async throws -> Result {
    do { return try await work() } catch { throw await plain(error) }
  }
}
