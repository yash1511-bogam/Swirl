import Foundation
import SQLite3

/// The library's parts for backups, imports and repairs: many transfers saved at once, and what can still be read of a
/// library that's damaged.
extension ResumeDatabase {
  private static let backupTransient = unsafeBitCast(-1, to: sqlite3_destructor_type.self)

  /// Puts transfers into the library at once: all of them or none.
  func addAll(_ rows: [(id: TorrentID, metainfo: Data?, rawInfo: Data?, resume: ResumeState)]) throws {
    guard !rows.isEmpty else { return }
    let encoder = JSONEncoder()
    let encoded = try rows.map { ($0.id, $0.metainfo, $0.rawInfo, try encoder.encode($0.resume)) }
    try step("BEGIN IMMEDIATE")
    do {
      for (id, metainfo, rawInfo, resume) in encoded {
        try run("INSERT OR REPLACE INTO torrents (id, metainfo, raw_info, resume, updated) VALUES (?1, ?2, ?3, ?4, ?5)") { db, statement in
          sqlite3_bind_text(statement, 1, id.rawValue, -1, Self.backupTransient)
          Self.bindBackup(statement, 2, metainfo)
          Self.bindBackup(statement, 3, rawInfo)
          Self.bindBackup(statement, 4, resume)
          sqlite3_bind_double(statement, 5, Date().timeIntervalSince1970)
          guard sqlite3_step(statement) == SQLITE_DONE else { throw failure(db) }
        }
      }
      try step("COMMIT")
    } catch {
      try? step("ROLLBACK")
      throw error
    }
  }

  /// What can still be read of a library that's damaged: every row on its own, so that one that can't be read doesn't take
  /// the others with it. A state that can't be read keeps its name and folder where those can be found, and loses its
  /// progress, which a check finds again.
  func salvage(downloadFolder: String) -> (rows: [StoredTorrent], lost: Int) {
    var ids: [String] = []
    _ = try? run("SELECT id FROM torrents") { _, statement in
      // Reading stops at the first page that can't be read. What came before it counts.
      while sqlite3_step(statement) == SQLITE_ROW, ids.count < 200_000 {
        if let text = sqlite3_column_text(statement, 0) { ids.append(String(cString: text)) }
      }
    }
    let decoder = JSONDecoder()
    var rows: [StoredTorrent] = []
    var lost = 0
    for id in ids {
      let row = try? run("SELECT metainfo, raw_info, resume FROM torrents WHERE id = ?1") { _, statement -> (Data?, Data?, Data?)? in
        sqlite3_bind_text(statement, 1, id, -1, Self.backupTransient)
        guard sqlite3_step(statement) == SQLITE_ROW else { return nil }
        return (Self.backupBlob(statement, 0), Self.backupBlob(statement, 1), Self.backupBlob(statement, 2))
      }
      guard let found = row else {
        lost += 1
        continue
      }
      let metainfo = found.0.flatMap { (try? Metainfo(data: $0)) != nil ? $0 : nil }
      let rawInfo = found.1.flatMap { (try? TorrentInfo.parse(rawInfo: $0)) != nil ? $0 : nil }
      if let data = found.2, let resume = try? decoder.decode(ResumeState.self, from: data) {
        rows.append(StoredTorrent(id: TorrentID(rawValue: id), metainfo: metainfo, rawInfo: rawInfo, resume: resume))
        continue
      }
      // Whatever can still be told of it.
      let loose = found.2.flatMap { (try? JSONSerialization.jsonObject(with: $0)) as? [String: Any] } ?? [:]
      let name = (loose["name"] as? String) ?? metainfo.flatMap { try? Metainfo(data: $0) }?.info.name ?? id
      var resume = ResumeState(name: name, savePath: (loose["savePath"] as? String) ?? downloadFolder)
      resume.labels = (loose["labels"] as? [String]) ?? []
      resume.magnetURI = loose["magnetURI"] as? String
      resume.destination = loose["destination"] as? String
      resume.userState = .paused
      resume.needsPlace = true
      guard metainfo != nil || rawInfo != nil || resume.magnetURI != nil else {
        lost += 1
        continue
      }
      rows.append(StoredTorrent(id: TorrentID(rawValue: id), metainfo: metainfo, rawInfo: rawInfo, resume: resume))
    }
    return (rows, lost)
  }

  private func step(_ sql: String) throws {
    try run(sql) { db, statement in
      guard sqlite3_step(statement) == SQLITE_DONE else { throw failure(db) }
    }
  }

  private static func bindBackup(_ statement: OpaquePointer?, _ index: Int32, _ data: Data?) {
    guard let data else {
      sqlite3_bind_null(statement, index)
      return
    }
    _ = data.withUnsafeBytes { raw in sqlite3_bind_blob(statement, index, raw.baseAddress, Int32(raw.count), backupTransient) }
  }

  private static func backupBlob(_ statement: OpaquePointer?, _ column: Int32) -> Data? {
    guard sqlite3_column_type(statement, column) != SQLITE_NULL, let bytes = sqlite3_column_blob(statement, column) else { return nil }
    return Data(bytes: bytes, count: Int(sqlite3_column_bytes(statement, column)))
  }
}
