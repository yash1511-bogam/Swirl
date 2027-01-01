#if os(Android)
import Android
#elseif os(Linux)
import Glibc
#else
import Darwin
#endif
import Foundation

/// What a download needs to go on after the app was closed, crashed or was ended by the system. It's written after the
/// file's bytes have reached the drive, so it never claims more than is there.
struct SavedDownload: Codable, Sendable {
  var version = 1
  var request: DownloadRequest
  var state: DownloadState
  var position: Int
  /// The file's name, once it's decided.
  var name: String?
  /// The unfinished file, inside the destination.
  var partPath: String?
  /// The finished file.
  var file: URL?
  var size: Int64?
  var type: String?
  /// What proved, by each address, that the file was the same one.
  var validators: [String: DownloadValidator] = [:]
  /// The bytes that are there.
  var done = ByteRanges()
  /// Bytes that the system's own background downloads load now (iOS), which the download's connections leave alone until
  /// they're taken back or given back (`DownloadEngine.handOff`).
  var lent = ByteRanges()
  /// The bytes that were checked with the hashes of their parts.
  var verified = ByteRanges()
  /// Checksums that came from the server or from a checksum file.
  var found: [DownloadDigest] = []
  /// Hashes of parts that came from a Metalink file the server pointed to.
  var foundPieces: DownloadPieces?
  /// Mirrors the server named.
  var foundMirrors: [DownloadMirror] = []
  /// Which address sent which bytes, to find out which one sent something wrong.
  var contributions: [String: ByteRanges] = [:]
  /// What a stream destination needs to continue.
  var checkpoint: Data?
  /// Part of the file left for a stream destination before it could be checked as a whole.
  var sentUnchecked = false
  var check = DownloadCheck()
  var warnings: [DownloadWarning] = []
  var error: DownloadError?
  var finished: Date?
  var canContinue = true
  var place: String?
  /// How often the file changed on the server, or the download had to start over.
  var restarts = 0

  init(request: DownloadRequest, position: Int) {
    self.request = request
    self.position = position
    state = .queued
  }

  private enum CodingKeys: String, CodingKey {
    case version, request, state, position, name, partPath, file, size, type, validators, done, verified, found, foundPieces, foundMirrors
    case contributions, checkpoint, sentUnchecked, check, warnings, error, finished, canContinue, place, restarts, lent
  }

  /// Only the request is needed. Whatever else can't be read starts out empty, so that a download from an earlier version opens.
  init(from decoder: any Decoder) throws {
    let values = try decoder.container(keyedBy: CodingKeys.self)
    request = try values.decode(DownloadRequest.self, forKey: .request)
    version = (try? values.decodeIfPresent(Int.self, forKey: .version)) ?? 1
    state = (try? values.decodeIfPresent(DownloadState.self, forKey: .state)) ?? .queued
    position = (try? values.decodeIfPresent(Int.self, forKey: .position)) ?? 0
    name = try? values.decodeIfPresent(String.self, forKey: .name)
    partPath = try? values.decodeIfPresent(String.self, forKey: .partPath)
    file = try? values.decodeIfPresent(URL.self, forKey: .file)
    size = try? values.decodeIfPresent(Int64.self, forKey: .size)
    type = try? values.decodeIfPresent(String.self, forKey: .type)
    validators = (try? values.decodeIfPresent([String: DownloadValidator].self, forKey: .validators)) ?? [:]
    done = (try? values.decodeIfPresent(ByteRanges.self, forKey: .done)) ?? ByteRanges()
    lent = (try? values.decodeIfPresent(ByteRanges.self, forKey: .lent)) ?? ByteRanges()
    verified = (try? values.decodeIfPresent(ByteRanges.self, forKey: .verified)) ?? ByteRanges()
    found = (try? values.decodeIfPresent([DownloadDigest].self, forKey: .found)) ?? []
    foundPieces = try? values.decodeIfPresent(DownloadPieces.self, forKey: .foundPieces)
    foundMirrors = (try? values.decodeIfPresent([DownloadMirror].self, forKey: .foundMirrors)) ?? []
    contributions = (try? values.decodeIfPresent([String: ByteRanges].self, forKey: .contributions)) ?? [:]
    checkpoint = try? values.decodeIfPresent(Data.self, forKey: .checkpoint)
    sentUnchecked = (try? values.decodeIfPresent(Bool.self, forKey: .sentUnchecked)) ?? false
    check = (try? values.decodeIfPresent(DownloadCheck.self, forKey: .check)) ?? DownloadCheck()
    warnings = (try? values.decodeIfPresent([DownloadWarning].self, forKey: .warnings)) ?? []
    error = try? values.decodeIfPresent(DownloadError.self, forKey: .error)
    finished = try? values.decodeIfPresent(Date.self, forKey: .finished)
    canContinue = (try? values.decodeIfPresent(Bool.self, forKey: .canContinue)) ?? true
    place = try? values.decodeIfPresent(String.self, forKey: .place)
    restarts = (try? values.decodeIfPresent(Int.self, forKey: .restarts)) ?? 0
  }
}

/// Keeps saved downloads in a folder, one file each, written so that a crash leaves either the old or the new one.
struct Journal: Sendable {
  let folder: URL

  private func file(_ id: DownloadID) -> URL { folder.appending(path: id.fileName + ".json", directoryHint: .notDirectory) }

  func save(_ download: SavedDownload) throws {
    try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    let encoder = JSONEncoder()
    encoder.outputFormatting = [.sortedKeys]
    let data = try encoder.encode(download)
    let target = file(download.request.id)
    let temporary = folder.appending(path: download.request.id.fileName + ".json.new", directoryHint: .notDirectory)
    let descriptor = open(temporary.path, O_WRONLY | O_CREAT | O_TRUNC | O_CLOEXEC, 0o600)
    guard descriptor >= 0 else { throw PartFile.failure(errno) }
    var written = 0
    while written < data.count {
      let count = data.withUnsafeBytes { raw in write(descriptor, raw.baseAddress! + written, data.count - written) }
      if count < 0, errno == EINTR { continue }
      guard count > 0 else {
        let code = errno
        close(descriptor)
        unlink(temporary.path)
        throw PartFile.failure(code)
      }
      written += count
    }
    // On the drive before it takes the old one's place.
    if fsync(descriptor) != 0 {
      let code = errno
      close(descriptor)
      unlink(temporary.path)
      throw PartFile.failure(code)
    }
    close(descriptor)
    guard rename(temporary.path, target.path) == 0 else {
      let code = errno
      unlink(temporary.path)
      throw PartFile.failure(code)
    }
  }

  /// Every download that can be read. One that can't is left where it is, untouched.
  func load() -> [SavedDownload] {
    guard let names = try? FileManager.default.contentsOfDirectory(atPath: folder.path) else { return [] }
    let decoder = JSONDecoder()
    var downloads: [SavedDownload] = []
    for name in names.sorted() where name.hasSuffix(".json") {
      let url = folder.appending(path: name, directoryHint: .notDirectory)
      guard let data = try? Data(contentsOf: url), data.count <= 64 << 20, let download = try? decoder.decode(SavedDownload.self, from: data) else {
        continue
      }
      // A file under another name isn't this download's.
      guard name == download.request.id.fileName + ".json", !downloads.contains(where: { $0.request.id == download.request.id }) else { continue }
      downloads.append(download)
    }
    return downloads.sorted { ($0.position, $0.request.added) < ($1.position, $1.request.added) }
  }

  func remove(_ id: DownloadID) {
    try? FileManager.default.removeItem(at: file(id))
  }
}
