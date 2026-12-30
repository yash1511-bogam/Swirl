import Foundation
import OSLog
import SQLite3

/// Everything needed to restore a torrent across launches.
struct ResumeState: Codable, Sendable {
  enum UserState: String, Codable, Sendable { case active, paused, stopped }

  var name: String
  var savePath: String
  var have: Data?
  var pieceCount: Int?
  var filePriorities: [Int]?
  var renames: [Int: [String]] = [:]
  /// The folder's name on disk, if it isn't the torrent's own.
  var folder: String?
  /// It isn't clear yet whether files with the same name are its own.
  var needsPlace: Bool?
  var userState: UserState = .active
  var forceStart = false
  var sequential = false
  var addedDate = Date()
  var completedDate: Date?
  var uploadedTotal: Int64 = 0
  var downloadedTotal: Int64 = 0
  var labels: [String] = []
  var downloadLimit: Int?
  var uploadLimit: Int?
  var trackers: [[String]] = []
  var peers: [PeerAddress] = []
  var queuePosition = 0
  var seedingSeconds: Double = 0
  var activeSeconds: Double = 0
  var ratioLimit: Double?
  var seedTimeLimitMinutes: Int?
  var errorMessage: String?
  var magnetURI: String?
  /// False while running; true after a clean stop. A torrent found running at launch was
  /// interrupted (crash, power loss), so pieces written after the last save are recovered.
  var cleanlyStopped: Bool?
  /// Transfer priority (raw `TransferPriority`); nil means normal.
  var priority: Int?
  /// Where files go instead of `savePath`, in the app's own words, and what has arrived there.
  var destination: String?
  var stream: StreamProgress?
}

struct StoredTorrent: Sendable {
  var id: TorrentID
  var metainfo: Data?
  var rawInfo: Data?
  var resume: ResumeState
}

/// The torrent library, stored in SQLite inside Application Support.
actor ResumeDatabase {
  private var db: OpaquePointer?
  private let logger = Logger(subsystem: "Swirl", category: "Database")
  private let encoder = JSONEncoder()
  private let decoder = JSONDecoder()

  /// Shown in messages, so that people know which file is meant.
  private let path: String
  /// Why the library couldn't be opened.
  private var problem: StorageError?
  private(set) var unreadable: [(id: TorrentID, name: String)] = []

  private struct Named: Decodable { var name: String }

  init(url: URL) {
    path = url.path
    try? FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
    var handle: OpaquePointer?
    var code = sqlite3_open_v2(url.path, &handle, SQLITE_OPEN_READWRITE | SQLITE_OPEN_CREATE | SQLITE_OPEN_FULLMUTEX, nil)
    if code == SQLITE_OK {
      _ = sqlite3_exec(handle, "PRAGMA journal_mode=WAL; PRAGMA synchronous=NORMAL;", nil, nil, nil)
      // A damaged file is only noticed here, because opening doesn't read it yet.
      code = sqlite3_exec(
        handle,
        """
        CREATE TABLE IF NOT EXISTS torrents (
          id TEXT PRIMARY KEY,
          metainfo BLOB,
          raw_info BLOB,
          resume BLOB NOT NULL,
          updated REAL NOT NULL
        );
        CREATE TABLE IF NOT EXISTS settings (key TEXT PRIMARY KEY, value BLOB);
        """, nil, nil, nil)
    }
    if code == SQLITE_OK {
      db = handle
    } else {
      // The file stays as it is: it may be possible to rescue it.
      problem = .io(handle.map { String(cString: sqlite3_errmsg($0)) } ?? String(cString: sqlite3_errstr(code)), path: url.path)
      sqlite3_close(handle)
    }
  }

  func close() {
    sqlite3_close(db)
    db = nil
  }

  /// The connection, or the reason why there's none.
  private func connection() throws -> OpaquePointer {
    guard let db else { throw problem ?? StorageError.io(String(cString: sqlite3_errstr(SQLITE_MISUSE)), path: path) }
    return db
  }

  private func failure(_ db: OpaquePointer) -> StorageError {
    let error = StorageError.io(String(cString: sqlite3_errmsg(db)), path: path)
    logger.error("\(error.localizedDescription)")
    return error
  }

  /// Prepares a statement, hands it over, and cleans up.
  private func run<R>(_ sql: String, _ body: (_ db: OpaquePointer, _ statement: OpaquePointer?) throws -> R) throws -> R {
    let db = try connection()
    var statement: OpaquePointer?
    guard sqlite3_prepare_v2(db, sql, -1, &statement, nil) == SQLITE_OK else { throw failure(db) }
    defer { sqlite3_finalize(statement) }
    return try body(db, statement)
  }

  func loadAll() throws -> [StoredTorrent] {
    try run("SELECT id, metainfo, raw_info, resume FROM torrents") { db, statement in
      var result: [StoredTorrent] = []
      unreadable = []
      var code = sqlite3_step(statement)
      while code == SQLITE_ROW {
        defer { code = sqlite3_step(statement) }
        guard let idText = sqlite3_column_text(statement, 0) else { continue }
        let id = TorrentID(rawValue: String(cString: idText))
        let metainfo = Self.blob(statement, 1)
        let rawInfo = Self.blob(statement, 2)
        guard let resumeData = Self.blob(statement, 3), let resume = try? decoder.decode(ResumeState.self, from: resumeData) else {
          logger.error("Skipping unreadable resume record \(id.rawValue)")
          let name = Self.blob(statement, 3).flatMap { try? decoder.decode(Named.self, from: $0) }?.name
          unreadable.append((id: id, name: name ?? metainfo.flatMap { try? Metainfo(data: $0) }?.info.name ?? id.rawValue))
          continue
        }
        result.append(StoredTorrent(id: id, metainfo: metainfo, rawInfo: rawInfo, resume: resume))
      }
      // Anything else means that it stopped early, and the list isn't complete.
      guard code == SQLITE_DONE else { throw failure(db) }
      return result.sorted { $0.resume.queuePosition < $1.resume.queuePosition }
    }
  }

  /// Puts a new transfer in the library.
  func add(id: TorrentID, metainfo: Data?, rawInfo: Data?, resume: ResumeState) throws {
    try write("INSERT OR REPLACE INTO torrents (id, metainfo, raw_info, resume, updated) VALUES (?1, ?2, ?3, ?4, ?5)", id, metainfo, rawInfo, resume)
  }

  /// Records how far a transfer in the library has come. Transfers save themselves in the background, so this
  /// can arrive after one was removed, and must not bring it back.
  func save(id: TorrentID, metainfo: Data?, rawInfo: Data?, resume: ResumeState) throws {
    try write(
      """
      UPDATE torrents SET metainfo = COALESCE(?2, metainfo), raw_info = COALESCE(?3, raw_info), resume = ?4, updated = ?5
      WHERE id = ?1
      """, id, metainfo, rawInfo, resume)
  }

  private func write(_ sql: String, _ id: TorrentID, _ metainfo: Data?, _ rawInfo: Data?, _ resume: ResumeState) throws {
    let resumeData = try encoder.encode(resume)
    try run(sql) { db, statement in
      sqlite3_bind_text(statement, 1, id.rawValue, -1, Self.transient)
      Self.bind(statement, 2, metainfo)
      Self.bind(statement, 3, rawInfo)
      Self.bind(statement, 4, resumeData)
      sqlite3_bind_double(statement, 5, Date().timeIntervalSince1970)
      guard sqlite3_step(statement) == SQLITE_DONE else { throw failure(db) }
    }
  }

  func delete(id: TorrentID) throws {
    try run("DELETE FROM torrents WHERE id = ?") { db, statement in
      sqlite3_bind_text(statement, 1, id.rawValue, -1, Self.transient)
      guard sqlite3_step(statement) == SQLITE_DONE else { throw failure(db) }
    }
  }

  func setValue(_ value: Data, for key: String) throws {
    try run("INSERT OR REPLACE INTO settings (key, value) VALUES (?, ?)") { db, statement in
      sqlite3_bind_text(statement, 1, key, -1, Self.transient)
      Self.bind(statement, 2, value)
      guard sqlite3_step(statement) == SQLITE_DONE else { throw failure(db) }
    }
  }

  /// Nil if nothing was saved under this name.
  func value(for key: String) throws -> Data? {
    try run("SELECT value FROM settings WHERE key = ?") { db, statement in
      sqlite3_bind_text(statement, 1, key, -1, Self.transient)
      switch sqlite3_step(statement) {
      case SQLITE_ROW: return Self.blob(statement, 0)
      case SQLITE_DONE: return nil
      default: throw failure(db)
      }
    }
  }

  private static let transient = unsafeBitCast(-1, to: sqlite3_destructor_type.self)

  private static func bind(_ statement: OpaquePointer?, _ index: Int32, _ data: Data?) {
    guard let data else {
      sqlite3_bind_null(statement, index)
      return
    }
    _ = data.withUnsafeBytes { raw in
      sqlite3_bind_blob(statement, index, raw.baseAddress, Int32(raw.count), transient)
    }
  }

  private static func blob(_ statement: OpaquePointer?, _ column: Int32) -> Data? {
    guard sqlite3_column_type(statement, column) != SQLITE_NULL, let bytes = sqlite3_column_blob(statement, column) else {
      return nil
    }
    return Data(bytes: bytes, count: Int(sqlite3_column_bytes(statement, column)))
  }
}
