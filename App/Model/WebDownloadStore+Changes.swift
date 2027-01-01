import DownloadKit
import Foundation
import TorrentEngine

extension SaveLocation {
  /// The folder on this device, if that's where it goes.
  var folder: URL? { if case .folder(let url) = self { url } else { nil } }
}

/// What changes about web downloads after they were added: more places for the file, and where a finished file goes, with
/// the folder for unfinished downloads and the names that categories give, as for torrents (D1).
extension WebDownloadStore {
  // MARK: Mirrors

  /// Another address of the same file, for a download that's in the list already. It never gets the download's sign-in.
  func addMirror(_ text: String, to id: String) async throws {
    guard let url = Self.address(text), url.scheme?.lowercased() != "magnet" else { throw DownloadError.notWebAddress }
    if let server { return try await server.addMirror(url, to: id) }
    try await engine.addMirror(url, to: DownloadID(id))
  }

  // MARK: Where finished files go

  /// The folder for a download's unfinished file: its category's own, or else the general one. Nil keeps it in `final`.
  func unfinishedFolder(for category: TransferCategory?, final: URL) -> URL? {
    let path = (category?.unfinishedFolder ?? settings.disk.tidied.unfinishedFolder)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
    guard path.hasPrefix("/"), !path.contains("\0") else { return nil }
    let folder = URL(filePath: path, directoryHint: .isDirectory)
    guard folder.standardizedFileURL.path != final.standardizedFileURL.path else { return nil }
    FolderAccess.remember(folder)
    return folder
  }

  /// Moves a finished file out of the folder for unfinished downloads to where it goes, with the name its category's pattern
  /// gives it, and never over another file. What goes wrong is said with what the category did, and the file stays.
  func placeFinished(_ download: WebDownload) async -> WebDownload {
    guard download.note.cloud == nil, download.state == .done, let file = download.status.file else { return download }
    let id = download.id
    let category = settings.categories.category(download.note.category)
    let pattern = category?.naming?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
    let final = download.note.finalFolder.map { URL(filePath: $0, directoryHint: .isDirectory) }
    // What the category's actions say about it begins again with this.
    change(id) { note in
      note.results = []
      note.problems = []
    }
    guard final != nil || !pattern.isEmpty else { return makeDownload(statuses[DownloadID(id)] ?? download.status) ?? download }
    var folders: [String] = []
    var name = file.lastPathComponent
    if !pattern.isEmpty {
      let host = download.status.url.host(percentEncoded: false).map { [$0.lowercased()] } ?? []
      let values = NamePattern.Values(
        name: name, category: category?.name, trackerHosts: host, finished: download.status.finished ?? .now, added: download.status.added, isFile: true)
      if let rendered = NamePattern(pattern).render(values) {
        folders = rendered.folders
        name = rendered.name
      }
    }
    let base = final ?? file.deletingLastPathComponent()
    let moved = await Task.detached { [folders, name] in Result { try Self.move(file, into: base, folders: folders, name: name) } }.value
    change(id) { $0.finalFolder = nil }
    switch moved {
    case .success(let url):
      if url != file { await engine.relocate(DownloadID(id), to: url) }
      var placed = makeDownload(statuses[DownloadID(id)] ?? download.status) ?? download
      placed.status.file = url
      placed.status.name = url.lastPathComponent
      return placed
    case .failure(let error):
      change(id) { $0.problems.append(String(localized: "The file couldn’t be moved to its folder: \(error.localizedDescription)")) }
      publish()
      return makeDownload(statuses[DownloadID(id)] ?? download.status) ?? download
    }
  }

  /// Finished files that were still in the folder for unfinished downloads when the app ended go where they belong.
  func placeLeftovers() {
    let engine = engine
    Task {
      for status in await engine.all where status.state == .done {
        guard let note = notes[status.id.rawValue], note.finalFolder != nil, note.cloud == nil else { continue }
        beginFinishing(status.id.rawValue)
        _ = await placeFinished(WebDownload(status: status, note: note, waiting: nil))
        endFinishing(status.id.rawValue)
      }
    }
  }

  /// Moves `file` to `name` in the folders below `base`, which are made where needed. A name that's taken gets a number.
  nonisolated static func move(_ file: URL, into base: URL, folders: [String], name: String) throws -> URL {
    let files = FileManager.default
    let folder = folders.reduce(base) { $0.appending(path: $1, directoryHint: .isDirectory) }
    if folder.standardizedFileURL.path == file.deletingLastPathComponent().standardizedFileURL.path, name == file.lastPathComponent { return file }
    guard files.fileExists(atPath: file.path) else { throw CocoaError(.fileNoSuchFile) }
    try files.createDirectory(at: folder, withIntermediateDirectories: true)
    guard let free = NamePattern.freeName(name, isFile: true, isTaken: { files.fileExists(atPath: folder.appending(path: $0).path) }) else {
      throw CocoaError(.fileWriteFileExists)
    }
    let target = folder.appending(path: free, directoryHint: .notDirectory)
    try files.moveItem(at: file, to: target)
    return target
  }
}
