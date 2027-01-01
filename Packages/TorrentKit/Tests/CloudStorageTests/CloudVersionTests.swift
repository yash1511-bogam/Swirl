import Foundation
import Synchronization
import Testing
@testable import CloudStorage

/// What services say about a file's version with every part of it that's read, and that headers that are damaged or
/// made up to harm say nothing.
@Suite("Versions of files that are read")
struct CloudVersionTests {
  static func answer(_ headers: [String: String], status: Int = 206) throws -> HTTPURLResponse {
    let url = try #require(URL(string: "https://example.com/film.bin"))
    return try #require(HTTPURLResponse(url: url, statusCode: status, httpVersion: "HTTP/1.1", headerFields: headers))
  }

  static func version(_ headers: [String: String]) throws -> CloudVersion? { try CloudVersion(answer(headers)) }

  @Test func anAnswerSaysItsTagItsTimeAndItsSize() throws {
    let headers = ["ETag": "\"9b2cf535f27731c974343645a3985328\"", "Last-Modified": "Wed, 21 Oct 2015 07:28:00 GMT", "Content-Range": "bytes 0-99/1234"]
    #expect(try Self.version(headers) == CloudVersion(tag: "\"9b2cf535f27731c974343645a3985328\"", modified: "Wed, 21 Oct 2015 07:28:00 GMT", size: 1234))
    // A weak tag stands for the same version, and a version id counts where there's no ETag.
    #expect(try Self.version(["ETag": "W/\"abc\""])?.tag == "\"abc\"")
    #expect(try Self.version(["x-amz-version-id": "3HL4kqtJlcpXroDTDmJ+rmSpXd3dIbrHY"])?.tag == "3HL4kqtJlcpXroDTDmJ+rmSpXd3dIbrHY")
  }

  @Test func damagedHeadersSayNothing() throws {
    #expect(try Self.version([:]) == nil)
    #expect(try Self.version(["ETag": String(repeating: "a", count: 10_000), "Last-Modified": " "]) == nil)
    for range in ["bytes 0-99/*", "bytes 0-99/", "bytes 0-99/-5", "bytes 0-99/12a", "bytes 0-99/ 12", "bytes 0-99/99999999999999999999", "items 0-99/100", "/100", ""] {
      #expect(CloudVersion.total(ofRange: range) == nil, "\(range)")
    }
    #expect(CloudVersion.total(ofRange: "bytes 0-99/100") == 100)
  }

  @Test func onlyWhatBothSayIsCompared() {
    let known = CloudVersion(tag: "a", modified: "m", size: 10)
    #expect(!known.contradicts(CloudVersion(tag: "a")))
    #expect(!known.contradicts(CloudVersion(modified: "m", size: 10)))
    #expect(!known.contradicts(CloudVersion()))
    #expect(known.contradicts(CloudVersion(tag: "b", modified: "m")))
    #expect(known.contradicts(CloudVersion(modified: "n")))
    #expect(known.contradicts(CloudVersion(size: 11)))
  }

  /// Sends at most 10 bytes at a time, and from the second part on says another version, as a file that's replaced while
  /// it's read.
  final class Replaced: CloudDrive {
    let parts = Mutex(0)
    let changes: Bool

    init(changes: Bool) { self.changes = changes }

    func list(_ folder: String) async throws -> [CloudItem] { [] }
    func createFolder(_ path: String) async throws {}
    func delete(_ item: CloudItem) async throws {}
    func write(to path: String, size: Int64?, resuming checkpoint: CloudCheckpoint?, progress: @escaping @Sendable (Int64) -> Void) async throws
      -> any CloudWriter
    { throw CloudError.readOnly }
    func read(_ item: CloudItem, range: Range<Int64>) async throws -> Data { try await readVersioned(item, range: range).data }

    func readVersioned(_ item: CloudItem, range: Range<Int64>) async throws -> CloudBytes {
      let part = parts.withLock { count -> Int in
        count += 1
        return count
      }
      let tag = changes && part > 1 ? "second" : "first"
      return CloudBytes(data: Data(repeating: UInt8(part), count: min(10, range.count)), version: CloudVersion(tag: tag, size: 100))
    }
  }

  @Test func partsOfOneReadThatSayAnotherVersionStopIt() async throws {
    let item = CloudItem(path: "film.bin", isFolder: false, size: 100)
    let whole = try await CloudFileReader.exactlyVersioned(0..<30, of: item, on: Replaced(changes: false))
    #expect(whole.data.count == 30 && whole.version == CloudVersion(tag: "first", size: 100))
    await #expect(throws: CloudError.changedMeanwhile("film.bin")) {
      _ = try await CloudFileReader.exactlyVersioned(0..<30, of: item, on: Replaced(changes: true))
    }
  }
}
