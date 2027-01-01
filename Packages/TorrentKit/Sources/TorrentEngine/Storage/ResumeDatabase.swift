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
  /// Those of its trackers that only go to the internet, by identity (`TrackerURL.identity`): the ones a paired device that
  /// doesn't manage named from afar (TorrentSession+FromAfar.swift). Nil for none, as in every transfer from before.
  var internetOnlyTrackers: [String]?
  /// Whether the DHT nodes its torrent file names (`nodes`) may only be on the internet, as for a torrent a paired device that
  /// doesn't manage this one added from afar (DHTNode+Internet.swift). Nil as in every transfer from before.
  var internetOnlyNodes: Bool?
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
  /// More places for the files: with `destination` they get them straight from the download too, without it a copy
  /// of what's saved here. Earlier versions had one place at most, which reads as none here.
  var copies: [String]?
  /// How far each copy of what's saved here got, by its place.
  var copyProgress: [String: StreamProgress]?
  /// Its category, and what happens once it's finished.
  var category: TransferCategoryState?
  /// When it last uploaded anything, and how many seeds its swarm had the last time a tracker said, for seeding by need.
  var lastUploaded: Date?
  var swarmSeeds: Int?
  /// How far a check of its files got, what its files looked like at the last safe point, and when it was last checked
  /// regularly: see TorrentController+Checking.swift.
  var check: SavedCheck?
  var fileStamps: FileStamps?
  var lastChecked: Date?
  /// What its files have at the end of their names while they aren't complete, such as ".part", from when it was added.
  var partEnding: String?
  /// Its web seeds, and which of them the person turned off or added: see TorrentController+WebSeeds.swift. Nil for
  /// transfers from before, which take them from their torrent then.
  var webSeeds: WebSeedList?
  /// Super seeding as the person chose it for this transfer, or nil for the automatic rule (TorrentController+Seeding.swift).
  var superSeeding: Bool?
  /// For a transfer to the cloud: what its files there looked like, those that changed, and whether they're looked for
  /// before anything is sent (TorrentController+CloudSeeding.swift).
  var cloudSeed: CloudSeedState?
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
    (db, problem) = Self.open(url)
  }

  private static func open(_ url: URL) -> (OpaquePointer?, StorageError?) {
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
    if code == SQLITE_OK { return (handle, nil) }
    // The file stays as it is: it may be possible to rescue it.
    let problem = StorageError.io(handle.map { String(cString: sqlite3_errmsg($0)) } ?? String(cString: sqlite3_errstr(code)), path: url.path)
    sqlite3_close(handle)
    return (nil, problem)
  }

  func close() {
    sqlite3_close(db)
    db = nil
  }

  /// Whether every page of the library can be read, as far as SQLite's quick check sees.
  var isHealthy: Bool {
    guard let db else { return false }
    var statement: OpaquePointer?
    guard sqlite3_prepare_v2(db, "PRAGMA quick_check", -1, &statement, nil) == SQLITE_OK else { return false }
    defer { sqlite3_finalize(statement) }
    guard sqlite3_step(statement) == SQLITE_ROW, let text = sqlite3_column_text(statement, 0) else { return false }
    return String(cString: text) == "ok"
  }

  /// Puts a damaged library aside, with its journal, and starts an empty one in its place. The old file stays as it was,
  /// for rescuing more of it later. Returns where it went.
  func startOver() throws -> URL {
    sqlite3_close(db)
    db = nil
    let url = URL(filePath: path)
    let stamp = Int(Date().timeIntervalSince1970)
    let aside = url.deletingPathExtension().appendingPathExtension("damaged-\(stamp)").appendingPathExtension(url.pathExtension.isEmpty ? "sqlite" : url.pathExtension)
    let files = FileManager.default
    var moved: [String] = []
    // The journal goes first, so that it can never be read into the new library.
    for ending in ["-wal", "-shm", ""] where files.fileExists(atPath: path + ending) {
      do {
        try files.moveItem(atPath: path + ending, toPath: aside.path + ending)
        moved.append(ending)
      } catch {
        // Without moving all of it, an empty library would take its place.
        for back in moved { try? files.moveItem(atPath: aside.path + back, toPath: path + back) }
        (db, problem) = Self.open(url)
        throw StorageError.io(error.localizedDescription, path: path)
      }
    }
    (db, problem) = Self.open(url)
    unreadable = []
    if let problem { throw problem }
    return aside
  }

  /// The connection, or the reason why there's none.
  private func connection() throws -> OpaquePointer {
    guard let db else { throw problem ?? StorageError.io(String(cString: sqlite3_errstr(SQLITE_MISUSE)), path: path) }
    return db
  }

  func failure(_ db: OpaquePointer) -> StorageError {
    let error = StorageError.io(String(cString: sqlite3_errmsg(db)), path: path)
    logger.error("\(error.kindForLog, privacy: .public) \(error.localizedDescription, privacy: .private)")
    ProblemLog.note(.library, error)
    return error
  }

  /// Prepares a statement, hands it over, and cleans up. Tables of other parts use it too (ResumeDatabase+History.swift).
  func run<R>(_ sql: String, _ body: (_ db: OpaquePointer, _ statement: OpaquePointer?) throws -> R) throws -> R {
    let db = try connection()
    // A test that makes the app crash copies the library between statements, never during one (CrashPoints.swift).
    let hold = CrashPoints.writing(at: path)
    defer { hold?.end() }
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
          logger.error("Skipping unreadable resume record \(id.rawValue, privacy: .private(mask: .hash))")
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
