import Foundation

/// Renaming and moving on an FTP server, with RNFR and RNTO, and searching by walking through the folders. Many servers
/// replace what has the new name without asking, so Swirl looks right before, as it does for uploads. Something could still
/// take the name in the moment between. FTP has no way to copy at the server, to say its free space or to make links.
extension FTPDrive {
  var capabilities: CloudCapabilities { [.rename, .move, .search] }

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
    try await ensureFree(path, besides: item)
    // Servers that don't tell "A" from "a" would see the file itself under a name that only differs in case.
    guard item.name.lowercased() == CloudPath.name(path).lowercased() else { return try await rename(item.path, to: path) }
    let step = CloudPath.join(CloudPath.parent(item.path), ".swirl-\(UUID().uuidString.prefix(8).lowercased())")
    try await rename(item.path, to: step)
    do { try await rename(step, to: path) } catch {
      try? await rename(step, to: item.path)
      throw error
    }
  }

  private func rename(_ path: String, to new: String) async throws {
    try await browsing.run(.init(command: "RNFR \(path)", then: "RNTO \(new)"), name: CloudPath.name(new))
  }

  func search(_ text: String, in folder: String) async throws -> [CloudItem] { try await searchByWalking(text, in: folder) }
}
