import Foundation

/// A shared folder on a server, signed in: what the drive does with files there (MS-SMB2 2.2.13 to 2.2.40, MS-FSCC).
/// Paths are the cloud's, from the connection's top folder, and become the server's names here.
final class SMBShare: Sendable {
  struct Handle: Sendable {
    let id: Data
    let size: Int64
    let isFolder: Bool
    let modified: Date?
  }

  /// One entry of a listing.
  struct Entry: Sendable {
    let name: String
    let size: Int64
    let attributes: UInt32
    let modified: Date?
  }

  enum Access {
    static let readData: UInt32 = 0x1, writeData: UInt32 = 0x2, readAttributes: UInt32 = 0x80, writeAttributes: UInt32 = 0x100
    static let delete: UInt32 = 0x10000, synchronize: UInt32 = 0x100000
  }
  enum Disposition {
    static let open: UInt32 = 1, create: UInt32 = 2, openIf: UInt32 = 3
  }
  enum Options {
    static let folder: UInt32 = 0x1, sequential: UInt32 = 0x4, file: UInt32 = 0x40, deleteOnClose: UInt32 = 0x1000, reparsePoint: UInt32 = 0x20_0000
  }
  static let folderAttribute: UInt32 = 0x10, linkAttribute: UInt32 = 0x400
  /// Most that a folder may have, so that a server can't make a listing fill the memory.
  static let mostEntries = 200_000

  let connection: SMBConnection
  let tree: UInt32
  private let base: [String]

  init(_ connection: SMBConnection, tree: UInt32, base: [String]) {
    self.connection = connection
    self.tree = tree
    self.base = base
  }

  var isClosed: Bool { connection.isClosed }
  /// How much one read or write may carry.
  var block: Int { min(connection.agreement.maxRead, connection.agreement.maxWrite, 1 << 20) }

  func close() { connection.close() }

  /// The server's name for a path: the top folder's, then each name, between backslashes.
  func name(_ path: String) throws -> String {
    let names = try path.split(separator: "/").map { try SMBName.checked(String($0)) }
    let whole = (base + names).joined(separator: "\\")
    guard whole.utf16.count <= 32_000 else { throw CloudError.invalidName }
    return whole
  }

  private func charge(_ bytes: Int) -> Int { connection.agreement.isLargeMTU ? max(1, (bytes - 1) / 65_536 + 1) : 1 }

  // MARK: Opening and closing

  func create(_ path: String, access: UInt32, disposition: UInt32, options: UInt32, sharing: UInt32 = 0x7, attributes: UInt32 = 0) async throws -> Handle {
    let encoded = SMBText.utf16(try name(path))
    var body = SMBFields(capacity: 56 + encoded.count)
    body.u16(57)
    body.byte(0)
    // No oplocks and no leases: nobody has to be told to give files back.
    body.byte(0)
    body.u32(2)
    body.u64(0)
    body.u64(0)
    body.u32(access)
    body.u32(attributes)
    body.u32(sharing)
    body.u32(disposition)
    body.u32(options)
    body.u16(UInt16(SMBHeader.size + 56))
    body.u16(UInt16(encoded.count))
    body.u32(0)
    body.u32(0)
    body.bytes(encoded)
    if encoded.isEmpty { body.byte(0) }
    let response = try await connection.send(SMBCommand.create, body.data, tree: tree)
    try response.check()
    let reader = response.reader
    guard try reader.u16(at: 64) == 89 else { throw SMBError.malformed }
    let size = try reader.u64(at: 112), found = try reader.u32(at: 120)
    return Handle(
      id: try reader.data(at: 128, count: 16), size: Int64(clamping: size), isFolder: found & Self.folderAttribute != 0,
      modified: SMBText.date(try reader.u64(at: 88)))
  }

  /// Closes a file. What went wrong while it was written can only show here.
  func close(_ handle: Handle) async throws {
    var body = SMBFields(capacity: 24)
    body.u16(24)
    body.u16(0)
    body.u32(0)
    body.bytes(handle.id)
    try await connection.send(SMBCommand.close, body.data, tree: tree).check()
  }

  /// Closes without waiting to hear how it went, where that doesn't matter anymore.
  /// Also when the task that asks was cancelled, which would stop a request before it's sent and leave the handle open.
  func release(_ handle: Handle) async { await Task { _ = try? await self.close(handle) }.value }

  /// Removes what an upload or copy that stopped left, for the same reason.
  func removeUnfinished(_ path: String) async { await Task { _ = try? await self.remove(path, isFolder: false) }.value }

  // MARK: Data

  func read(_ handle: Handle, at offset: Int64, count: Int) async throws -> Data {
    var body = SMBFields(capacity: 49)
    body.u16(49)
    body.byte(0x50)
    body.byte(0)
    body.u32(UInt32(count))
    body.u64(UInt64(offset))
    body.bytes(handle.id)
    body.u32(0)
    body.u32(0)
    body.u32(0)
    body.u16(0)
    body.u16(0)
    body.byte(0)
    let response = try await connection.send(SMBCommand.read, body.data, tree: tree, charge: charge(count), timeout: .seconds(30 + count / 32_768))
    if response.status == SMBStatus.endOfFile { return Data() }
    try response.check()
    let reader = response.reader
    guard try reader.u16(at: 64) == 17 else { throw SMBError.malformed }
    // More than was asked for would land where something else belongs.
    return try response.field(offset: Int(try reader.u8(at: 66)), length: Int(try reader.u32(at: 68)), atLeast: SMBHeader.size + 16, most: count)
  }

  func write(_ handle: Handle, _ data: Data, at offset: Int64) async throws {
    var body = SMBFields(capacity: 48 + data.count)
    body.u16(49)
    body.u16(UInt16(SMBHeader.size + 48))
    body.u32(UInt32(data.count))
    body.u64(UInt64(offset))
    body.bytes(handle.id)
    body.u32(0)
    body.u32(0)
    body.u16(0)
    body.u16(0)
    body.u32(0)
    body.bytes(data)
    let response = try await connection.send(SMBCommand.write, body.data, tree: tree, charge: charge(data.count), timeout: .seconds(30 + data.count / 32_768))
    try response.check()
    guard try response.reader.u16(at: 64) == 17, try response.reader.u32(at: 68) == UInt32(data.count) else { throw SMBError.malformed }
  }

  /// Until this returns, what was written may only be in the server's memory.
  func flush(_ handle: Handle) async throws {
    var body = SMBFields(capacity: 24)
    body.u16(24)
    body.u16(0)
    body.u32(0)
    body.bytes(handle.id)
    try await connection.send(SMBCommand.flush, body.data, tree: tree, timeout: .seconds(120)).check()
  }
}

// MARK: - Folders and information

extension SMBShare {
  /// What's in a folder, without "." and "..", and without links, whose targets aren't looked at (like SFTP).
  func list(_ path: String) async throws -> [CloudItem] {
    let handle = try await create(
      path, access: Access.readData | Access.readAttributes | Access.synchronize, disposition: Disposition.open, options: Options.folder)
    var items: [CloudItem] = [], first = true, received = 0
    do {
      while true {
        let pattern = SMBText.utf16("*")
        var body = SMBFields(capacity: 34)
        body.u16(33)
        body.byte(1)
        body.byte(first ? 1 : 0)
        body.u32(0)
        body.bytes(handle.id)
        body.u16(UInt16(SMBHeader.size + 32))
        body.u16(UInt16(pattern.count))
        body.u32(65_536)
        body.bytes(pattern)
        first = false
        let response = try await connection.send(SMBCommand.queryDirectory, body.data, tree: tree)
        // Windows says "no such file" when nothing matches at all.
        if response.status == SMBStatus.noMoreFiles || response.status == SMBStatus.noSuchFile { break }
        try response.check()
        let reader = response.reader
        guard try reader.u16(at: 64) == 9 else { throw SMBError.malformed }
        let output = try response.field(offset: Int(try reader.u16(at: 66)), length: Int(try reader.u32(at: 68)), atLeast: SMBHeader.size + 8, most: 65_536)
        guard !output.isEmpty else { break }
        let found = try Self.entries(output)
        // Entries that are left out count too, so that a server can't repeat "." forever.
        received += found.count
        guard received <= Self.mostEntries else { throw CloudError.tooManyFiles(Self.mostEntries) }
        for entry in found {
          guard entry.attributes & Self.linkAttribute == 0, entry.name != ".", entry.name != ".." else { continue }
          let name = SMBName.decode(entry.name)
          guard CloudPath.isValidName(name) else { continue }
          let isFolder = entry.attributes & Self.folderAttribute != 0
          items.append(CloudItem(path: CloudPath.join(path, name), isFolder: isFolder, size: isFolder ? nil : entry.size, modified: entry.modified))
        }
      }
    } catch {
      await release(handle)
      throw error
    }
    await release(handle)
    return items
  }

  /// FILE_DIRECTORY_INFORMATION entries (MS-FSCC 2.4.10), each where the one before says.
  static func entries(_ output: Data) throws -> [Entry] {
    let reader = SMBReader(output)
    var result: [Entry] = [], position = 0
    while true {
      let next = Int(try reader.u32(at: position))
      let length = Int(try reader.u32(at: position + 60))
      let raw = try reader.data(at: position + 64, count: length)
      guard let name = SMBText.string(raw), !name.isEmpty else { throw SMBError.malformed }
      result.append(
        Entry(
          name: name, size: Int64(clamping: try reader.u64(at: position + 40)), attributes: try reader.u32(at: position + 56),
          modified: SMBText.date(try reader.u64(at: position + 24))))
      if next == 0 { return result }
      // Forward only, past this entry, so that no entry is read twice.
      guard next >= 64 + length else { throw SMBError.malformed }
      position += next
      guard position < output.count, result.count < 65_536 else { throw SMBError.malformed }
    }
  }

  /// Information about an open file or its file system (MS-SMB2 2.2.37).
  func query(_ handle: Handle, type: UInt8, kind: UInt8, size: Int) async throws -> Data {
    var body = SMBFields(capacity: 41)
    body.u16(41)
    body.byte(type)
    body.byte(kind)
    body.u32(UInt32(size))
    body.u16(0)
    body.u16(0)
    body.u32(0)
    body.u32(0)
    body.u32(0)
    body.bytes(handle.id)
    body.byte(0)
    let response = try await connection.send(SMBCommand.queryInfo, body.data, tree: tree)
    try response.check()
    let reader = response.reader
    guard try reader.u16(at: 64) == 9 else { throw SMBError.malformed }
    return try response.field(offset: Int(try reader.u16(at: 66)), length: Int(try reader.u32(at: 68)), atLeast: SMBHeader.size + 8, most: size)
  }

  func set(_ handle: Handle, kind: UInt8, _ data: Data) async throws {
    var body = SMBFields(capacity: 32 + data.count)
    body.u16(33)
    body.byte(1)
    body.byte(kind)
    body.u32(UInt32(data.count))
    body.u16(UInt16(SMBHeader.size + 32))
    body.u16(0)
    body.u32(0)
    body.bytes(handle.id)
    body.bytes(data)
    try await connection.send(SMBCommand.setInfo, body.data, tree: tree).check()
  }

  /// How large a file is now (FileStandardInformation).
  func size(_ handle: Handle) async throws -> Int64 {
    let data = try await query(handle, type: 1, kind: 5, size: 24)
    guard data.count >= 16 else { throw SMBError.malformed }
    return Int64(clamping: try SMBReader(data).u64(at: 8))
  }

  /// Cuts a file that was continued after a longer try (FileEndOfFileInformation).
  func setSize(_ handle: Handle, _ size: Int64) async throws {
    var data = SMBFields()
    data.u64(UInt64(size))
    try await set(handle, kind: 20, data.data)
  }

  /// Gives an item another name, never one that's taken: the server refuses with a collision then (FileRenameInformation).
  func rename(_ path: String, to new: String) async throws {
    let target = SMBText.utf16(try name(new))
    let handle = try await create(path, access: Access.delete | Access.readAttributes | Access.synchronize, disposition: Disposition.open, options: Options.reparsePoint)
    var data = SMBFields(capacity: 24 + target.count)
    data.byte(0)
    data.zeros(7)
    data.u64(0)
    data.u32(UInt32(target.count))
    data.bytes(target)
    // Windows wants at least the size of the structure.
    data.zeros(24 - data.count)
    do { try await set(handle, kind: 10, data.data) } catch {
      await release(handle)
      throw error
    }
    try await close(handle)
  }

  /// Deletes a file, or a folder that's empty, when it's closed.
  func remove(_ path: String, isFolder: Bool) async throws {
    let handle = try await create(
      path, access: Access.delete | Access.readAttributes | Access.synchronize, disposition: Disposition.open,
      options: (isFolder ? Options.folder : Options.file) | Options.deleteOnClose | Options.reparsePoint)
    try await close(handle)
  }

  /// Makes a folder and those it's in. One that's there already is fine, a file with its name isn't.
  func makeFolders(_ path: String) async throws {
    guard !path.isEmpty else { return }
    do {
      try await makeFolder(path)
    } catch SMBError.status(SMBStatus.objectPathNotFound) {
      try await makeFolders(CloudPath.parent(path))
      try await makeFolder(path)
    }
  }

  private func makeFolder(_ path: String) async throws {
    do {
      let handle = try await create(path, access: Access.readAttributes | Access.synchronize, disposition: Disposition.openIf, options: Options.folder)
      await release(handle)
    } catch SMBError.status(SMBStatus.notADirectory) {
      throw CloudError.alreadyExists(CloudPath.name(path))
    }
  }

  /// Whether anything has this name: a file, a folder or a link.
  func exists(_ path: String) async throws -> Bool {
    do {
      let handle = try await create(path, access: Access.readAttributes | Access.synchronize, disposition: Disposition.open, options: Options.reparsePoint)
      await release(handle)
      return true
    } catch SMBError.status(let code) where [SMBStatus.objectNameNotFound, SMBStatus.objectPathNotFound, SMBStatus.noSuchFile].contains(code) {
      return false
    }
  }

  /// The size of the file system, and what's left of it for this user (FileFsFullSizeInformation).
  func space() async throws -> (total: Int64, available: Int64, free: Int64) {
    let handle = try await create("", access: Access.readAttributes | Access.synchronize, disposition: Disposition.open, options: Options.folder)
    let data: Data
    do { data = try await query(handle, type: 2, kind: 7, size: 32) } catch {
      await release(handle)
      throw error
    }
    await release(handle)
    let reader = SMBReader(data)
    guard data.count >= 32 else { throw SMBError.malformed }
    let unit = Int64(clamping: UInt64(try reader.u32(at: 24)) &* UInt64(try reader.u32(at: 28)))
    func bytes(_ offset: Int) throws -> Int64 {
      let (value, isTooLarge) = Int64(clamping: try reader.u64(at: offset)).multipliedReportingOverflow(by: unit)
      return isTooLarge ? .max : value
    }
    guard unit > 0 else { throw SMBError.malformed }
    return (try bytes(0), try bytes(8), try bytes(16))
  }
}

// MARK: - Copies

extension SMBShare {
  /// Copies a file on the server, without the bytes coming through this device, where the server can
  /// (FSCTL_SRV_COPYCHUNK_WRITE). Otherwise they do, a block at a time. Never onto something that's there.
  func copyFile(_ source: String, to target: String) async throws {
    let from = try await create(source, access: Access.readData | Access.readAttributes | Access.synchronize, disposition: Disposition.open, options: Options.file)
    let to: Handle
    do {
      to = try await create(
        target, access: Access.readData | Access.writeData | Access.readAttributes | Access.synchronize, disposition: Disposition.create,
        options: Options.file | Options.sequential, sharing: 0x1)
    } catch {
      await release(from)
      throw error
    }
    do {
      let copied = try await copyOnServer(from, to)
      var offset = copied
      while offset < from.size {
        let data = try await read(from, at: offset, count: block)
        guard !data.isEmpty else { break }
        try await write(to, data, at: offset)
        offset += Int64(data.count)
      }
      try await flush(to)
      guard try await size(to) == from.size else { throw CloudError.damaged(CloudPath.name(target)) }
      try await close(to)
    } catch {
      await release(to)
      await removeUnfinished(target)
      await release(from)
      throw error
    }
    await release(from)
  }

  /// How far the server copied by itself.
  private func copyOnServer(_ from: Handle, _ to: Handle) async throws -> Int64 {
    guard from.size > 0 else { return 0 }
    let (status, key) = try await connection.ioctl(0x0014_0078, file: from.id, input: Data(), tree: tree, most: 32)
    guard status == SMBStatus.success, key.count >= 24 else { return 0 }
    var offset: Int64 = 0, chunk = 1 << 20, most = 16, adjustments = 0
    while offset < from.size {
      var chunks: [(start: Int64, length: Int)] = [], position = offset
      while chunks.count < most, position < from.size {
        let length = Int(min(Int64(chunk), from.size - position))
        chunks.append((position, length))
        position += Int64(length)
      }
      var input = SMBFields(capacity: 32 + 24 * chunks.count)
      input.bytes(key.prefix(24))
      input.u32(UInt32(chunks.count))
      input.u32(0)
      for part in chunks {
        input.u64(UInt64(part.start))
        input.u64(UInt64(part.start))
        input.u32(UInt32(part.length))
        input.u32(0)
      }
      let (status, output) = try await connection.ioctl(0x0014_80F2, file: to.id, input: input.data, tree: tree, most: 12, timeout: .seconds(300))
      guard output.count >= 12 else { return offset }
      let reader = SMBReader(output)
      if status == SMBStatus.invalidParameter, adjustments < 3 {
        // The answer says how much the server takes at once.
        adjustments += 1
        most = min(max(Int(try reader.u32(at: 0)), 1), 256)
        chunk = min(max(Int(try reader.u32(at: 4)), 4_096), 1 << 20)
        continue
      }
      let total = Int64(try reader.u32(at: 8))
      guard status == SMBStatus.success, total > 0, total <= position - offset else { return offset }
      offset += total
    }
    return offset
  }
}
