import Foundation
import OSLog
import Synchronization

/// A connection whose files are encrypted on this device before they leave it, in rclone's crypt format (`CryptCipher`).
/// It wraps the service's own drive: that one only ever sees encrypted names and contents, and this one shows what they
/// were. Everything works as before, through the inner drive: listing, playing and seeking (a range is read as the chunks
/// that hold it), uploads in parts that can be continued, folders, renaming, moving, copying and deleting. Links to share
/// aren't offered, because they'd only lead to encrypted bytes, and searching walks through the folders, because the
/// service can't search names it can't read.
public final class CryptDrive: CloudDrive {
  /// The service's own drive.
  public let inner: any CloudDrive
  /// The settings without the passwords.
  public let settings: CloudEncryption
  /// Where the encrypted files are at the service.
  let base: String

  private let recipe: Recipe
  private let made = Mutex<Task<CryptCipher, any Error>?>(nil)
  /// The keys once they're made, for what can't wait for them.
  private let ready = Mutex<CryptCipher?>(nil)
  /// The nonce of each file whose header was read, by where it is and what it looked like then.
  private let headers = Mutex<[String: [UInt8]]>([:])
  /// Where items are at the service whose names there aren't the ones they'd be given now, such as files that are still
  /// on their way under a temporary name. Learned while listing.
  private let aliases = Mutex<[String: String]>([:])
  /// How many items the last look into each folder left out, because they didn't decrypt.
  private let hidden = Mutex<[String: Int]>([:])
  private static let logger = Logger(subsystem: "Swirl", category: "Cloud")
  private static let mostRemembered = 10_000

  private struct Recipe: Sendable {
    var password: String
    var salt: String
    var names: CloudEncryption.Names
    var encryptsFolderNames: Bool
    var encoding: CloudEncryption.Encoding

    func make() throws -> CryptCipher {
      CryptCipher(
        keys: try CryptCipher.keys(password: password, salt: salt), names: names, encryptsFolderNames: encryptsFolderNames, encoding: encoding)
    }
  }

  /// Nothing is worked out until it's used: making the keys takes a moment and 16 MiB.
  /// - Throws: `CryptError.noPassword` or `CryptError.invalidFolder`.
  public init(_ inner: any CloudDrive, _ encryption: CloudEncryption) throws {
    guard !encryption.password.isEmpty else { throw CryptError.noPassword }
    guard let base = encryption.folderPath else { throw CryptError.invalidFolder }
    self.inner = inner
    self.base = base
    settings = encryption.withoutPasswords
    recipe = Recipe(
      password: encryption.password, salt: encryption.salt, names: encryption.names, encryptsFolderNames: encryption.encryptsFolderNames,
      encoding: encryption.encoding)
  }

  /// For tests: keys made from raw bytes, without scrypt.
  init(_ inner: any CloudDrive, cipher: CryptCipher, folder: String = "") {
    self.inner = inner
    base = folder
    settings = CloudEncryption(password: "", names: cipher.names, encryptsFolderNames: cipher.encryptsFolderNames, encoding: cipher.encoding, folder: folder)
    recipe = Recipe(password: "", salt: "", names: cipher.names, encryptsFolderNames: cipher.encryptsFolderNames, encoding: cipher.encoding)
    made.withLock { $0 = Task<CryptCipher, any Error> { cipher } }
    ready.withLock { $0 = cipher }
  }

  /// The keys, made once, off the caller's thread.
  func cipher() async throws -> CryptCipher {
    let task = made.withLock { task in
      if let task { return task }
      let new = Task.detached(priority: .userInitiated) { [recipe] in try recipe.make() }
      task = new
      return new
    }
    let cipher = try await task.value
    ready.withLock { $0 = cipher }
    return cipher
  }

  /// How many items the last look into a folder left out, because they aren't encrypted with these passwords and settings.
  public func hiddenCount(in folder: String) -> Int { hidden.withLock { $0[folder] ?? 0 } }

  // MARK: Places

  /// Where something is at the service.
  func place(_ path: String, isFolder: Bool) async throws -> String {
    guard !path.isEmpty else { return base }
    if let alias = alias(of: path) { return alias }
    let cipher = try await self.cipher()
    // Below a folder that has a name of its own at the service, the rest goes on from there.
    var above = CloudPath.parent(path)
    while !above.isEmpty, alias(of: above) == nil { above = CloudPath.parent(above) }
    let encrypted: String
    do {
      if above.isEmpty {
        encrypted = CloudPath.join(base, try cipher.encryptedPath(path, isFolder: isFolder))
      } else {
        let rest = String(path.dropFirst(above.count + 1))
        encrypted = CloudPath.join(alias(of: above) ?? base, try cipher.encryptedPath(rest, isFolder: isFolder))
      }
    } catch {
      throw CryptError.nameTooLong(CloudPath.name(path))
    }
    // Services take names of at most 255 bytes, and encrypted ones are longer than what they were.
    guard encrypted.split(separator: "/").allSatisfy({ CloudPath.isValidName(String($0)) }) else { throw CryptError.nameTooLong(CloudPath.name(path)) }
    return encrypted
  }

  /// The item as the service knows it.
  func innerItem(_ item: CloudItem) async throws -> CloudItem {
    CloudItem(
      path: try await place(item.path, isFolder: item.isFolder), isFolder: item.isFolder,
      size: item.isFolder ? item.size : item.size.map(CryptCipher.encryptedSize), modified: item.modified, remoteID: item.remoteID)
  }

  /// What a path at the service is called here, if it's below the folder for encrypted files and decrypts.
  func plainPath(of innerPath: String, isFolder: Bool) async -> String? {
    if let known = aliases.withLock({ $0.first { $0.value == innerPath }?.key }) { return known }
    guard let cipher = try? await self.cipher() else { return nil }
    return plainPath(of: innerPath, isFolder: isFolder, with: cipher)
  }

  /// The same with the keys at hand, without what's remembered of names that differ.
  private func plainPath(of innerPath: String, isFolder: Bool, with cipher: CryptCipher) -> String? {
    let rest: Substring
    if base.isEmpty {
      rest = innerPath[...]
    } else {
      guard innerPath.hasPrefix(base + "/") else { return nil }
      rest = innerPath.dropFirst(base.count + 1)
    }
    return cipher.decryptedPath(String(rest), isFolder: isFolder)
  }

  private func alias(of path: String) -> String? { aliases.withLock { $0[path] } }

  /// Unfinished uploads at the service, with the paths they have here where these passwords decrypt them, so that the list
  /// of them shows names the person knows. Only once the keys are made: this doesn't wait for them.
  func shown(_ uploads: [UnfinishedUpload]) -> [UnfinishedUpload] {
    guard let cipher = ready.withLock({ $0 }) else { return uploads }
    return uploads.map { upload in
      var upload = upload
      let inner = upload.path
      let known = aliases.withLock { $0.first { $0.value == inner }?.key }
      if let plain = known ?? plainPath(of: upload.path, isFolder: false, with: cipher) { upload.shownPath = plain }
      return upload
    }
  }

  /// Forgets what's known of an item that moved or is gone, and of everything inside it.
  func forget(_ path: String) {
    aliases.withLock { aliases in
      for key in aliases.keys where key == path || key.hasPrefix(path + "/") { aliases[key] = nil }
    }
  }

  func remember(_ found: [String: String]) {
    guard !found.isEmpty else { return }
    aliases.withLock { aliases in
      if aliases.count + found.count > Self.mostRemembered { aliases = [:] }
      aliases.merge(found) { $1 }
    }
  }

  // MARK: Listing

  /// What a header was read for: where the file is and what it looked like then, since a file that's replaced gets a new nonce.
  func nonceKey(_ item: CloudItem) -> String {
    "\(item.path)\n\(item.size ?? -1)\n\(item.modified?.timeIntervalSince1970 ?? 0)\n\(item.remoteID ?? "")"
  }

  func nonces(_ key: String) -> [UInt8]? { headers.withLock { $0[key] } }

  func remember(_ nonce: [UInt8], _ key: String) {
    headers.withLock { headers in
      if headers.count >= 512 { headers = [:] }
      headers[key] = nonce
    }
  }

  func forgetNonce(_ key: String) { _ = headers.withLock { $0.removeValue(forKey: key) } }

  public func list(_ folder: String) async throws -> [CloudItem] {
    let cipher = try await self.cipher()
    let innerFolder = try await place(folder, isFolder: true)
    let items: [CloudItem]
    do { items = try await inner.list(innerFolder) } catch CloudError.notFound where folder.isEmpty {
      // The folder for encrypted files appears with the first file in it.
      hidden.withLock { $0[folder] = 0 }
      return []
    } catch {
      throw await plain(error)
    }
    var found: [String: (item: CloudItem, isExact: Bool)] = [:]
    var order = [String](), left = 0
    var innerPaths: [String: String] = [:]
    for item in items {
      guard let (name, isExact) = Self.decrypt(item, with: cipher) else {
        left += 1
        continue
      }
      let path = CloudPath.join(folder, name)
      var plain = CloudItem(path: path, isFolder: item.isFolder, size: item.size, modified: item.modified, remoteID: item.remoteID)
      if !item.isFolder, let size = item.size {
        // One that's still on its way can have any size. Any other with a size no encrypted file has is damaged, and shown
        // without one, so that it can be deleted.
        plain.size = CryptCipher.decryptedSize(size)
      }
      if let earlier = found[path] {
        // Two names at the service for the same one: the one it would be given now counts.
        left += 1
        if earlier.isExact || !isExact { continue }
      } else {
        order.append(path)
      }
      found[path] = (plain, isExact)
      innerPaths[path] = isExact ? nil : item.path
    }
    // Those that are exact are found by encrypting their names again, and the others by what's remembered here.
    aliases.withLock { aliases in
      for path in order where innerPaths[path] == nil { aliases[path] = nil }
    }
    remember(innerPaths)
    if left > 0 {
      Self.logger.notice("Left out \(left, privacy: .public) items that don't decrypt with this connection's passwords and settings")
    }
    hidden.withLock { hidden in
      if hidden.count > Self.mostRemembered { hidden = [:] }
      hidden[folder] = left
    }
    return order.compactMap { found[$0]?.item }
  }

  /// The name here of one item at the service, and whether its name there is exactly the one it would be given now.
  private static func decrypt(_ item: CloudItem, with cipher: CryptCipher) -> (name: String, isExact: Bool)? {
    let name = item.name
    if let plain = cipher.decryptedName(name, isFolder: item.isFolder) {
      let isExact = (try? cipher.encryptedName(plain, isFolder: item.isFolder)) == name
      // Only encrypted names can differ in ways that don't matter, such as capital letters. Obfuscated ones that don't come
      // back the same aren't Swirl's or rclone's.
      if isExact || cipher.names == .standard { return (plain, isExact) }
    }
    // A file on its way, under the temporary name of servers that would otherwise show it before it's complete.
    if !item.isFolder, name.hasSuffix(".part"), let plain = cipher.decryptedName(String(name.dropLast(5)), isFolder: false),
      CloudPath.isValidName(plain + ".part")
    {
      return (plain + ".part", false)
    }
    return nil
  }
}
