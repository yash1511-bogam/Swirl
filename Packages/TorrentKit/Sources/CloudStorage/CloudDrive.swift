#if os(Android) || os(Linux)
import Crypto
#else
import CryptoKit
#endif
import Foundation

/// One connected service. Every path starts at the connection's top folder.
public protocol CloudDrive: Sendable {
  func list(_ folder: String) async throws -> [CloudItem]
  func createFolder(_ path: String) async throws
  /// Deletes a file, or a folder with everything in it.
  func delete(_ item: CloudItem) async throws
  /// Starts a file. Folders on the way are created. Nothing that's there is ever replaced, also not something that gets the
  /// name while the file is on its way: then this or `finish` throws `CloudError.alreadyExists`, unless the service can
  /// give the file another free name at the end, which its `receipt` says. Choose a name that's free (`freeName(like:)`).
  /// - Parameters:
  ///   - size: How large it will be, where that's known. Some services need it for large files.
  ///   - checkpoint: Where an earlier writer for the same file left off.
  ///   - progress: Gets the bytes sent so far, which go back when part of it has to be sent again.
  func write(to path: String, size: Int64?, resuming checkpoint: CloudCheckpoint?, progress: @escaping @Sendable (Int64) -> Void) async throws
    -> any CloudWriter
  /// Reads part of a file, for playing it without downloading it.
  func read(_ item: CloudItem, range: Range<Int64>) async throws -> Data
  /// The same, with the version the service said the bytes are from, where it says one (CloudVersion.swift).
  func readVersioned(_ item: CloudItem, range: Range<Int64>) async throws -> CloudBytes
  /// Lets go of connections that are kept open.
  func close() async

  // What the browser and one-way sync do, where the service can (`capabilities`). The rest throw `CloudError.unsupported`
  // (CloudManagement.swift). None of them ever replaces something: a name that's taken throws `CloudError.alreadyExists`.
  /// Gives a file or folder another name in its folder, and says where it is now.
  func rename(_ item: CloudItem, to name: String) async throws -> CloudItem
  /// Moves a file or folder into another folder of this connection, with its name.
  func move(_ item: CloudItem, to folder: String) async throws -> CloudItem
  /// Copies a file or folder into another folder of this connection, at the service, without going through this device.
  func copy(_ item: CloudItem, to folder: String) async throws -> CloudItem
  /// How much room the storage has, as far as the service says.
  func space() async throws -> CloudSpace
  /// An address that lets anyone who has it open the file, for as long as the service keeps such links.
  func shareLink(for item: CloudItem) async throws -> URL
  /// Like `shareLink(for:)`, for as long as chosen, where the service lets links end (`linkLifetimes`).
  func shareLink(for item: CloudItem, lasting lifetime: CloudLinkLifetime) async throws -> URL
  /// Files and folders anywhere inside a folder whose names have the text in them, as many as `CloudSearch.most`.
  func search(_ text: String, in folder: String) async throws -> [CloudItem]
  /// Which of these it can do.
  var capabilities: CloudCapabilities { get }
  /// How long its links can last, the usual one first. Empty where that can't be chosen.
  var linkLifetimes: [CloudLinkLifetime] { get }
}

/// How much a file that's read back goes through memory at a time.
private let readBackChunk = 4 << 20

extension CloudDrive {
  public func close() async {}

  /// An SFTP server's key, to recognize it next time.
  public var sftpHostKey: String? {
    get async {
      let drive: any CloudDrive = (self as? CryptDrive)?.inner ?? self
      return await (drive as? SFTPDrive)?.hostKey
    }
  }

  /// Makes sure files can really be saved here: looks around, then uploads and deletes a tiny file.
  /// Returns whether deleting works, which some keys aren't allowed to do.
  public func validate() async throws -> Bool {
    // A mistyped password would show an empty folder, and start a second set of files beside the first.
    if let crypt = self as? CryptDrive { try await crypt.checkKeys() }
    _ = try await list("")
    let name = "swirl-test-\(UUID().uuidString.prefix(8).lowercased()).txt"
    let file = FileManager.default.temporaryDirectory.appending(path: name)
    try Data("Swirl checked that it can save files here. You can delete this file.\n".utf8).write(to: file)
    defer { try? FileManager.default.removeItem(at: file) }
    let place: String
    do {
      place = try await upload(file, to: name) { _ in }?.path ?? name
    } catch CloudError.accessDenied {
      throw CloudError.readOnly
    }
    do {
      let item = try await list("").first { $0.name == CloudPath.name(place) } ?? CloudItem(path: place, isFolder: false)
      try await delete(item)
      return true
    } catch CloudError.accessDenied {
      return false
    }
  }

  /// Reads a file back and compares it with what was sent, for services that state no checksum of their own. It goes
  /// through memory a few megabytes at a time, and that's counted.
  /// - Parameters:
  ///   - sha256: Of what was sent, from the writer's receipt.
  ///   - progress: Gets the bytes read so far.
  /// - Returns: Whether the file there is the one that was sent.
  public func readBack(_ path: String, size: Int64, sha256: Data, progress: @escaping @Sendable (Int64) -> Void = { _ in }) async throws -> Bool {
    guard let item = try await list(CloudPath.parent(path)).first(where: { $0.path == path && !$0.isFolder }) else {
      throw CloudError.notFound(CloudPath.name(path))
    }
    if let found = item.size, found != size { return false }
    let memory = try await WriterMemory.open(need: readBackChunk)
    defer { memory.close() }
    var hash = SHA256()
    var offset: Int64 = 0
    while offset < size {
      try Task.checkCancellation()
      let end = min(offset + Int64(readBackChunk), size)
      let room = try await memory.take(Int(end - offset), waiting: true)
      let data = try await read(item, range: offset..<end)
      // A server that sends nothing more, or more than was asked for, doesn't have what was sent.
      guard !data.isEmpty, Int64(data.count) <= end - offset else { return false }
      hash.update(data: data)
      offset += Int64(data.count)
      room?.release()
      progress(offset)
    }
    return Data(hash.finalize()) == sha256
  }
}

extension CloudAccount {
  /// Opens a connection with this account's keys. Nothing is sent until it's used.
  public func makeDrive() throws -> any CloudDrive {
    if let field = missingField { throw CloudError.missingField(field) }
    let drive: any CloudDrive
    switch provider {
    case .backblaze, .r2, .s3, .gcs: drive = S3Drive(self)
    case .azure: drive = AzureDrive(self)
    case .ftp: drive = FTPDrive(self)
    case .sftp: drive = SFTPDrive(self)
    case .smb: drive = SMBDrive(self)
    case .webdav: drive = WebDAVDrive(self)
    // Its files can't be reached anymore, encrypted or not.
    case .retired: return RetiredDrive(name: retired?.name ?? "")
    }
    // Files are encrypted here before the service gets them, where the person chose that.
    guard let encryption else { return drive }
    return try CryptDrive(drive, encryption)
  }
}
