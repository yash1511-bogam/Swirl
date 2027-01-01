import CloudStorage
import DownloadKit
import Foundation
import TorrentEngine

/// Web downloads as a backup keeps them (`BackupPart.webDownloads`): what each one asks for, what the app knows about it, and
/// how far it got. Their sign-ins are a part of their own, only in a backup with a password (`BackupPart.webSignIns`).
struct WebDownloadBackup: Codable {
  struct Entry: Codable {
    var request: DownloadRequest
    var note: WebDownloadNote
    var state: DownloadState
    /// The finished file, on the device the backup was made on.
    var file: String?
    var size: Int64?
    var finished: Date?
    var check: DownloadCheck?
  }

  /// A later version that changes what's in here gives it a new number, and still reads this one.
  static let version = 1
  var version = WebDownloadBackup.version
  var downloads: [Entry]

  private enum CodingKeys: String, CodingKey { case version, downloads }

  init(downloads: [Entry]) { self.downloads = downloads }

  /// A download that can't be read is left out, and the others still come back.
  init(from decoder: any Decoder) throws {
    let c = try decoder.container(keyedBy: CodingKeys.self)
    version = try c.decode(Int.self, forKey: .version)
    downloads = (try c.decodeIfPresent([Loose<Entry>].self, forKey: .downloads) ?? []).compactMap(\.value)
  }

  private struct Loose<Value: Decodable>: Decodable {
    let value: Value?
    init(from decoder: any Decoder) throws { value = try? Value(from: decoder) }
  }
}

extension WebDownloadStore {
  /// The web downloads for a backup, and with `withSecrets` the sign-ins they have. Nil for what there's nothing of.
  func backup(withSecrets: Bool) async -> (downloads: Data?, signIns: Data?) {
    var entries: [WebDownloadBackup.Entry] = []
    var secrets: [String: DownloadSignIn] = [:]
    for status in await engine.all {
      guard let request = await engine.request(of: status.id) else { continue }
      var note = notes[status.id.rawValue] ?? WebDownloadNote(id: status.id.rawValue)
      // What's lent to this device's system or held by its conditions doesn't belong to another one.
      note.isWithSystem = false
      note.isHeld = false
      entries.append(
        WebDownloadBackup.Entry(
          request: request, note: note, state: status.state, file: status.state == .done ? status.file?.path : nil, size: status.size, finished: status.finished,
          check: status.check))
      if withSecrets, note.hasSignIn, let signIn = await signIns.signIn(for: status.id), !signIn.isEmpty { secrets[status.id.rawValue] = signIn }
    }
    let encoder = JSONEncoder()
    encoder.outputFormatting = [.sortedKeys]
    let downloads = entries.isEmpty ? nil : try? encoder.encode(WebDownloadBackup(downloads: entries))
    let signIns = secrets.isEmpty ? nil : try? encoder.encode(secrets)
    return (downloads, signIns)
  }

  /// Brings back the web downloads of a backup that aren't in the list. Unfinished ones wait paused and begin again; finished
  /// ones come back with their file, where it's still there. Folders are those of this device (`map`, or the usual folder
  /// for one that isn't here), and the cloud places those of the connections here (`accounts`, the backup's IDs to this
  /// device's). Sign-ins come back for the downloads they belong to. Returns how many came back.
  func restore(backup data: Data, signIns secrets: Data?, map: FolderMap, accounts: [String: String], inside: BackupStore.Inside? = nil) async -> Int {
    guard let backup = try? JSONDecoder().decode(WebDownloadBackup.self, from: data), backup.version <= WebDownloadBackup.version else { return 0 }
    let saved = secrets.flatMap { try? JSONDecoder().decode([String: DownloadSignIn].self, from: $0) } ?? [:]
    let files = FileManager.default
    var restored = 0
    for entry in backup.downloads.prefix(DownloadPlanner.limit) {
      let id = entry.request.id.rawValue
      guard notes[id] == nil, await engine.status(of: entry.request.id) == nil else { continue }
      var request = entry.request
      var note = entry.note
      note.id = id
      note.isWithSystem = false
      note.isHeld = false
      note.finalFolder = nil
      var finished: URL?
      switch request.destination {
      case .folder(let folder):
        let mapped = map.map(folder.path).map { URL(filePath: $0, directoryHint: .isDirectory) } ?? folder
        // From another device, only a folder inside those it may name (Backup+FromAfar.swift).
        let isHere = files.fileExists(atPath: mapped.path) && (inside.map { $0(mapped.path) != nil } ?? true)
        request.destination = .folder(isHere ? mapped : settings.downloadFolder)
        if entry.state == .done {
          guard let path = entry.file, let file = map.map(path).map({ URL(filePath: $0) }) ?? Optional(URL(filePath: path)), files.fileExists(atPath: file.path),
            inside.map({ $0(file.path) != nil }) ?? true
          else {
            continue
          }
          finished = file
        }
      case .stream:
        // A file that went to the cloud is there already, and one on its way goes on where that connection is here too.
        guard entry.state != .done, let cloud = note.cloud, let account = accounts[cloud.account.uuidString].flatMap(UUID.init(uuidString:)) else { continue }
        let location = CloudLocation(account: account, path: cloud.path)
        note.cloud = location
        note.cloudFile = nil
        request.destination = .stream(CloudDownloadPlaces.place(id: id, location: location))
      }
      if !note.isSettled { note.isSettled = entry.state == .done }
      if let signIn = saved[id], !signIn.isEmpty {
        signIns.set(signIn, for: id)
        note.hasSignIn = true
      } else {
        note.hasSignIn = false
      }
      notes[id] = note
      if let page = note.page.flatMap(URL.init(string:)) { pages.note(page, for: id) }
      do {
        try await engine.adopt(request, finished: finished, on: entry.finished, size: entry.size, check: entry.check ?? DownloadCheck())
        restored += 1
      } catch {
        notes[id] = nil
        signIns.set(nil, for: id)
      }
    }
    saveSignIns()
    save()
    publish()
    return restored
  }
}
