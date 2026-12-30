import Foundation
import Testing
@testable import CloudStorage

/// Saves files on a real FTP server. There's none on a Mac, so it only runs when one is given:
/// FTP_TEST_SERVER=127.0.0.1:2121:name:password swift test --filter FTPServerTests
@Suite("FTP server", .enabled(if: ProcessInfo.processInfo.environment["FTP_TEST_SERVER"] != nil), .serialized, .timeLimit(.minutes(1)))
struct FTPServerTests {
  private func drive() throws -> FTPDrive {
    let parts = try #require(ProcessInfo.processInfo.environment["FTP_TEST_SERVER"]).split(separator: ":").map(String.init)
    let values: [CloudField: String] = [.host: parts[0], .port: parts[1], .username: parts[2], .password: parts[3], .security: FTPSecurity.none.rawValue]
    return FTPDrive(CloudAccount(provider: .ftp, name: "", values: values))
  }

  @Test func givesFilesTheirNameWhenTheyAreComplete() async throws {
    let drive = try drive(), data = Data((0..<3_000_000).map { UInt8(truncatingIfNeeded: $0 &* 7) })
    for round in 1...2 {
      let writer = try await drive.write(to: "a folder/film.mp4", size: Int64(data.count), resuming: nil) { _ in }
      try await writer.write(data.prefix(2_000_000))
      try await Task.sleep(for: .milliseconds(500))
      #expect(try await drive.list("a folder").map(\.name).contains("film.mp4") == (round == 2))
      try await writer.write(data.dropFirst(2_000_000))
      if round == 1 { try await writer.finish() } else {
        // The one that's there stays.
        await #expect(throws: CloudError.alreadyExists("film.mp4")) { try await writer.finish() }
        await writer.cancel()
      }
      let items = try await drive.list("a folder")
      #expect(items.map(\.name) == ["film.mp4"] && items.first?.size == Int64(data.count))
    }
    #expect(try await drive.read(CloudItem(path: "a folder/film.mp4", isFolder: false), range: 0..<Int64(data.count)) == data)
    let writer = try await drive.write(to: "a folder/other.mp4", size: nil, resuming: nil) { _ in }
    try await writer.write(data)
    await writer.cancel()
    #expect(try await drive.list("a folder").map(\.name) == ["film.mp4"])
    try await drive.delete(CloudItem(path: "a folder", isFolder: true))
    #expect(try await drive.list("").isEmpty)
    await drive.close()
  }
}
