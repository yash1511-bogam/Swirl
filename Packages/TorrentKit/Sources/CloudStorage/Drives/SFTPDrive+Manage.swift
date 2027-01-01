import Foundation

/// Renaming, moving, copying, space and searching on an SFTP server. Renaming never replaces anything: Swirl looks
/// first, and version 3 refuses a name that's taken. Copying and space need what OpenSSH added to SFTP ("copy-data" since
/// 9.0, "statvfs@openssh.com"). Servers that lack them throw `CloudError.unsupported` there, and the apps copy through this
/// device instead. SFTP has no links, and searching walks through the folders.
extension SFTPDrive {
  var capabilities: CloudCapabilities { [.rename, .move, .copy, .space, .search] }

  func rename(_ item: CloudItem, to name: String) async throws -> CloudItem {
    guard let path = try renamedPath(item, to: name) else { return item }
    try await relocate(item, to: path)
    return await moved(item, to: path)
  }

  func move(_ item: CloudItem, to folder: String) async throws -> CloudItem {
    guard let path = try movedPath(item, into: folder) else { return item }
    try await relocate(item, to: path)
    return await moved(item, to: path)
  }

  private func relocate(_ item: CloudItem, to path: String) async throws {
    let client = try await connection.ready()
    try await ensureFree(path, besides: item)
    // Servers that don't tell "A" from "a" would see the file itself under a name that only differs in case.
    guard item.name.lowercased() == CloudPath.name(path).lowercased() else { return try await client.rename(item.path, to: path) }
    let step = CloudPath.join(CloudPath.parent(item.path), ".swirl-\(UUID().uuidString.prefix(8).lowercased())")
    try await client.rename(item.path, to: step)
    do { try await client.rename(step, to: path) } catch {
      try? await client.rename(step, to: item.path)
      throw error
    }
  }

  /// Copies at the server, with "copy-data", into a new file that only gets its name once it's complete and as large as the
  /// original. A folder is copied file by file. What was made before something went wrong is removed again.
  func copy(_ item: CloudItem, to folder: String) async throws -> CloudItem {
    let client = try await connection.ready()
    guard client.offers["copy-data"] != nil else { throw CloudError.unsupported }
    let path = try copiedPath(item, into: folder)
    try await ensureFree(path)
    guard item.isFolder else {
      try await copyFile(item, to: path, client)
      return await moved(item, to: path)
    }
    let inside = try await everything(in: item.path)
    try await client.createFolder(path)
    do {
      for child in inside {
        try Task.checkCancellation()
        let target = path + child.path.dropFirst(item.path.count)
        if child.isFolder { try await client.createFolder(target) } else { try await copyFile(child, to: target, client) }
      }
    } catch {
      try? await delete(CloudItem(path: path, isFolder: true))
      throw error
    }
    return await moved(item, to: path)
  }

  private func copyFile(_ item: CloudItem, to path: String, _ client: SFTPClient) async throws {
    let unfinished = CloudPath.unfinished(path), name = CloudPath.name(path)
    let source = try client.handle(
      try await client.send(3) {
        $0.sftpString(client.full(item.path))
        $0.sftpInteger(1)  // Reading.
        $0.sftpInteger(0)
      }, item.name)
    defer { Task { try? await client.closeHandle(source) } }
    // Never onto something that's there, not even another upload on its way.
    let target = try await client.open(unfinished, isNew: true)
    do {
      let reply = try await client.send(200) {
        $0.sftpString("copy-data")
        $0.sftpString(source)
        $0.sftpLong(0)
        $0.sftpLong(0)  // To the end.
        $0.sftpString(target)
        $0.sftpLong(0)
      }
      try client.check(reply, name, isWriting: true)
      try await client.closeHandle(target)
      let size = try await client.size(of: unfinished)
      if let size, let expected = item.size, size != expected { throw CloudError.damaged(name) }
      try await client.rename(unfinished, to: path)
    } catch {
      try? await client.closeHandle(target)
      try? await client.removeFile(unfinished)
      throw error
    }
  }

  /// The free space of the file system the files are on, as "statvfs@openssh.com" says.
  func space() async throws -> CloudSpace {
    let client = try await connection.ready()
    guard client.offers["statvfs@openssh.com"] != nil else { throw CloudError.unsupported }
    let reply = try await client.send(200) {
      $0.sftpString("statvfs@openssh.com")
      $0.sftpString(client.full(""))
    }
    guard reply.kind == 201 else {
      try client.check(reply, "")
      throw CloudError.unsupported
    }
    return try Self.space(fromStatvfs: reply.body)
  }

  /// Block size, fragment size, blocks, free blocks, blocks available to the person, and six more numbers that aren't needed.
  static func space(fromStatvfs body: Data) throws -> CloudSpace {
    var reader = SFTPReader(body)
    _ = try reader.long()
    let fragment = try reader.long(), blocks = try reader.long(), free = try reader.long(), available = try reader.long()
    func bytes(_ count: UInt64) -> Int64? {
      let (product, overflow) = count.multipliedReportingOverflow(by: fragment == 0 ? 1 : fragment)
      return overflow || product > UInt64(Int64.max) ? nil : Int64(product)
    }
    return CloudSpace(total: bytes(blocks), used: blocks >= free ? bytes(blocks - free) : nil, available: bytes(available))
  }

  func search(_ text: String, in folder: String) async throws -> [CloudItem] { try await searchByWalking(text, in: folder) }
}

extension Data {
  fileprivate mutating func sftpInteger(_ value: UInt32) { Swift.withUnsafeBytes(of: value.bigEndian) { append(contentsOf: $0) } }
  fileprivate mutating func sftpLong(_ value: UInt64) { Swift.withUnsafeBytes(of: value.bigEndian) { append(contentsOf: $0) } }
  fileprivate mutating func sftpString(_ value: Data) {
    sftpInteger(UInt32(value.count))
    append(value)
  }
  fileprivate mutating func sftpString(_ value: String) { sftpString(Data(value.utf8)) }
}
