import Foundation
import SQLite3

/// The history of what moved, in a table of its own in the library: one row for each day, category and tracker, with at
/// most `TransferHistory.rowsPerDay` rows a day and the last `TransferHistory.keptDays` days.
extension ResumeDatabase {
  private static let historyTransient = unsafeBitCast(-1, to: sqlite3_destructor_type.self)

  /// Makes its table, if it isn't there yet.
  func prepareHistory() throws {
    try run(
      """
      CREATE TABLE IF NOT EXISTS history (
        day TEXT NOT NULL,
        category TEXT NOT NULL,
        tracker TEXT NOT NULL,
        downloaded INTEGER NOT NULL DEFAULT 0,
        uploaded INTEGER NOT NULL DEFAULT 0,
        finished INTEGER NOT NULL DEFAULT 0,
        PRIMARY KEY (day, category, tracker)
      )
      """
    ) { db, statement in
      guard sqlite3_step(statement) == SQLITE_DONE else { throw failure(db) }
    }
  }

  /// Adds what moved to what's there, and forgets the oldest days. All of it or nothing.
  func addHistory(_ entries: [HistoryEntry]) throws {
    guard !entries.isEmpty else { return }
    try prepareHistory()
    try execute("BEGIN IMMEDIATE")
    do {
      var rows: [String: Int] = [:]
      for entry in entries {
        var entry = entry
        if try !hasHistoryRow(entry) {
          let count = try rows[entry.day] ?? historyRows(on: entry.day)
          if count >= TransferHistory.rowsPerDay {
            entry.category = ""
            entry.tracker = TransferHistory.everythingElse
          } else {
            rows[entry.day] = count + 1
          }
        }
        try addToHistory(entry)
      }
      try run("DELETE FROM history WHERE day NOT IN (SELECT DISTINCT day FROM history ORDER BY day DESC LIMIT ?1)") { db, statement in
        sqlite3_bind_int64(statement, 1, Int64(TransferHistory.keptDays))
        guard sqlite3_step(statement) == SQLITE_DONE else { throw failure(db) }
      }
      try execute("COMMIT")
    } catch {
      try? execute("ROLLBACK")
      throw error
    }
  }

  /// The history from a day on ("2026-03-29"), or all of it, oldest first.
  func history(since day: String?) throws -> [HistoryEntry] {
    try prepareHistory()
    return try run(
      "SELECT day, category, tracker, downloaded, uploaded, finished FROM history WHERE day >= ?1 ORDER BY day, category, tracker LIMIT ?2"
    ) { db, statement in
      sqlite3_bind_text(statement, 1, day ?? "", -1, Self.historyTransient)
      sqlite3_bind_int64(statement, 2, Int64(TransferHistory.maximumRows))
      var entries: [HistoryEntry] = []
      var code = sqlite3_step(statement)
      while code == SQLITE_ROW {
        entries.append(
          HistoryEntry(
            day: Self.text(statement, 0), category: Self.text(statement, 1), tracker: Self.text(statement, 2),
            downloaded: sqlite3_column_int64(statement, 3), uploaded: sqlite3_column_int64(statement, 4),
            finished: Int(clamping: sqlite3_column_int64(statement, 5))))
        code = sqlite3_step(statement)
      }
      guard code == SQLITE_DONE else { throw failure(db) }
      return entries
    }
  }

  /// Deletes all of the history.
  func deleteHistory() throws {
    try prepareHistory()
    try execute("DELETE FROM history")
  }

  private func hasHistoryRow(_ entry: HistoryEntry) throws -> Bool {
    try run("SELECT 1 FROM history WHERE day = ?1 AND category = ?2 AND tracker = ?3") { db, statement in
      bindKey(statement, entry)
      switch sqlite3_step(statement) {
      case SQLITE_ROW: return true
      case SQLITE_DONE: return false
      default: throw failure(db)
      }
    }
  }

  private func historyRows(on day: String) throws -> Int {
    try run("SELECT COUNT(*) FROM history WHERE day = ?1") { db, statement in
      sqlite3_bind_text(statement, 1, day, -1, Self.historyTransient)
      guard sqlite3_step(statement) == SQLITE_ROW else { throw failure(db) }
      return Int(clamping: sqlite3_column_int64(statement, 0))
    }
  }

  private func addToHistory(_ entry: HistoryEntry) throws {
    try run(
      """
      INSERT INTO history (day, category, tracker, downloaded, uploaded, finished) VALUES (?1, ?2, ?3, ?4, ?5, ?6)
      ON CONFLICT(day, category, tracker) DO UPDATE SET downloaded = downloaded + excluded.downloaded,
        uploaded = uploaded + excluded.uploaded, finished = finished + excluded.finished
      """
    ) { db, statement in
      bindKey(statement, entry)
      sqlite3_bind_int64(statement, 4, max(entry.downloaded, 0))
      sqlite3_bind_int64(statement, 5, max(entry.uploaded, 0))
      sqlite3_bind_int64(statement, 6, Int64(max(entry.finished, 0)))
      guard sqlite3_step(statement) == SQLITE_DONE else { throw failure(db) }
    }
  }

  private func bindKey(_ statement: OpaquePointer?, _ entry: HistoryEntry) {
    sqlite3_bind_text(statement, 1, entry.day, -1, Self.historyTransient)
    sqlite3_bind_text(statement, 2, entry.category, -1, Self.historyTransient)
    sqlite3_bind_text(statement, 3, entry.tracker, -1, Self.historyTransient)
  }

  private func execute(_ sql: String) throws {
    try run(sql) { db, statement in
      guard sqlite3_step(statement) == SQLITE_DONE else { throw failure(db) }
    }
  }

  private static func text(_ statement: OpaquePointer?, _ column: Int32) -> String {
    sqlite3_column_text(statement, column).map { String(cString: $0) } ?? ""
  }
}
