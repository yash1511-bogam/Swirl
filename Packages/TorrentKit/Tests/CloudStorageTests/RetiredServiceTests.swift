import Foundation
import Testing
@testable import CloudStorage

/// Earlier versions saved connections to Box, OneDrive, Google Drive and Dropbox, which this one doesn't work with. They still
/// open with the rest, say so, never reach the service, and are written again as they were until the person removes them.
@Suite("Connections to services Swirl no longer works with")
struct RetiredServiceTests {
  /// A list as 0.25 and the builds after it saved it, with one connection of every kind that's gone and one that stays.
  private static let saved = """
    [
      {"id": "6F0E3B1C-2A4D-4C5E-9F60-718293A4B5C6", "provider": "s3", "name": "Films", "added": 700000000,
       "values": {"keyID": "AKIA", "secretKey": "s3-secret", "region": "eu-west-1", "bucket": "films"}},
      {"id": "1A2B3C4D-5E6F-4A7B-8C9D-0E1F2A3B4C5D", "provider": "box", "name": "Work Box", "added": 700000001,
       "values": {"clientID": "box-client", "clientSecret": "box-secret", "enterpriseID": "42"}},
      {"id": "2B3C4D5E-6F7A-4B8C-9D0E-1F2A3B4C5D6E", "provider": "oneDrive", "name": "OneDrive", "added": 700000002,
       "values": {"tenantID": "tenant", "clientID": "app", "clientSecret": "graph-secret", "userEmail": "ada@example.com"}, "hostKey": null},
      {"id": "3C4D5E6F-7A8B-4C9D-8E0F-2A3B4C5D6E7F", "provider": "googleDrive", "name": "Drive", "added": 700000003, "values": {},
       "signIn": {"id": "4D5E6F7A-8B9C-4D0E-9F1A-3B4C5D6E7F80", "service": "google", "client": "client", "accessToken": "access",
                  "refreshToken": "refresh", "expires": 700003600.5, "renewed": 700000003, "identity": {"name": "Ada", "email": "ada@example.com"},
                  "scopes": ["https://www.googleapis.com/auth/drive.file"], "isPersonal": true}},
      {"id": "4D5E6F7A-8B9C-4DAE-8F1A-3B4C5D6E7F81", "provider": "dropbox", "name": "Dropbox", "added": 700000004, "values": {},
       "signIn": {"id": "5E6F7A8B-9C0D-4E1F-8A2B-4C5D6E7F8091", "service": "dropbox", "accessToken": "a", "refreshToken": null}}
    ]
    """

  private func decoded() throws -> [CloudAccount] { try JSONDecoder().decode([CloudAccount].self, from: Data(Self.saved.utf8)) }

  @Test func anOldListStillOpens() throws {
    let accounts = try decoded()
    #expect(accounts.map(\.name) == ["Films", "Work Box", "OneDrive", "Drive", "Dropbox"])
    #expect(accounts[0].provider == .s3 && accounts[0].retired == nil && accounts[0][.secretKey] == "s3-secret")
    #expect(accounts.dropFirst().allSatisfy { $0.provider == .retired })
    #expect(accounts.dropFirst().map { $0.retired?.kind } == ["box", "oneDrive", "googleDrive", "dropbox"])
    #expect(accounts.dropFirst().map { $0.retired?.name } == ["Box", "OneDrive", "Google Drive", "Dropbox"])
    #expect(accounts[1].retired?.problem.contains("Box") == true)
    // Nothing is missing, so nothing asks to be filled in.
    #expect(accounts.allSatisfy { $0.missingField == nil })
    #expect(!CloudProvider.allCases.contains(.retired))
  }

  @Test func neverReachesTheService() async throws {
    let box = try #require(try decoded().first { $0.retired?.kind == "box" })
    let drive = try box.makeDrive()
    #expect(drive.retirement == CloudError.retired("Box").localizedDescription)
    #expect(drive.capabilities.isEmpty && !drive.keepsUnfinishedUploads && !drive.canHandOverUploads)
    await #expect(throws: CloudError.retired("Box")) { _ = try await drive.list("") }
    await #expect(throws: CloudError.retired("Box")) { _ = try await drive.validate() }
    await #expect(throws: CloudError.retired("Box")) { _ = try await drive.read(CloudItem(path: "a", isFolder: false), range: 0..<1) }
    #expect(CloudProblem(CloudError.retired("Box")) == .other)
    // A connection that still works has no such words.
    #expect(try decoded()[0].makeDrive().retirement == nil)
  }

  @Test func isWrittenAgainAsItWas() throws {
    let accounts = try decoded()
    let written = try JSONEncoder().encode(accounts)
    let objects = try #require(try JSONSerialization.jsonObject(with: written) as? [[String: Any]])
    let original = try #require(try JSONSerialization.jsonObject(with: Data(Self.saved.utf8)) as? [[String: Any]])
    #expect(objects.map { $0["provider"] as? String } == ["s3", "box", "oneDrive", "googleDrive", "dropbox"])
    // Every key and sign-in stays in the encrypted file until the connection is removed.
    #expect((objects[1]["values"] as? [String: String]) == (original[1]["values"] as? [String: String]))
    #expect((objects[2]["values"] as? [String: String])?["clientSecret"] == "graph-secret")
    for index in [3, 4] {
      let kept = try #require(objects[index]["signIn"] as? [String: Any]), before = try #require(original[index]["signIn"] as? [String: Any])
      #expect(NSDictionary(dictionary: kept).isEqual(to: before), "\(index)")
    }
    #expect(objects[0]["signIn"] == nil && objects[1]["signIn"] == nil)
    // Read again, it's the same.
    #expect(try JSONDecoder().decode([CloudAccount].self, from: written) == accounts)
  }

  @Test func otherNamesAreStillRefused() {
    for name in ["retired", "nextcloud", "", "Box"] {
      let text = Self.saved.replacingOccurrences(of: "\"provider\": \"dropbox\"", with: "\"provider\": \"\(name)\"")
      #expect(throws: DecodingError.self, "\(name)") { _ = try JSONDecoder().decode([CloudAccount].self, from: Data(text.utf8)) }
    }
  }

  @Test func aServersConnectionIsShownTheSameWay() throws {
    let id = UUID()
    let shown = try #require(CloudAccount(retired: "oneDrive", id: id, name: "Team", added: .now))
    #expect(shown.provider == .retired && shown.retired?.name == "OneDrive" && shown.id == id)
    #expect(CloudAccount(retired: "s3", id: id, name: "", added: .now) == nil)
    #expect(CloudAccount(retired: "retired", id: id, name: "", added: .now) == nil)
  }

  @Test func notesOfTheirUnfinishedUploadsAreLeftOut() throws {
    let notes = """
      [{"owner": "6F0E3B1C-2A4D-4C5E-9F60-718293A4B5C6", "kind": "s3", "path": "a.bin", "token": "upload", "started": 700000000},
       {"owner": "1A2B3C4D-5E6F-4A7B-8C9D-0E1F2A3B4C5D", "kind": "box", "path": "b.bin", "token": "session", "started": 700000001},
       {"owner": "2B3C4D5E-6F7A-4B8C-9D0E-1F2A3B4C5D6E", "kind": "oneDrive", "path": "c.bin", "token": "https://x.test/up", "started": 700000002},
       {"owner": "3C4D5E6F-7A8B-4C9D-8E0F-2A3B4C5D6E7F", "kind": "googleDrive", "path": "d.bin", "token": "g", "started": 700000003}]
      """
    let saved = try JSONDecoder().decode([UploadLedger.Saved].self, from: Data(notes.utf8))
    #expect(saved.compactMap(\.entry).map(\.token) == ["upload"])
    // A kind nobody ever saved is still damage, as before.
    let damaged = notes.replacingOccurrences(of: "\"kind\": \"box\"", with: "\"kind\": \"tape\"")
    #expect(throws: DecodingError.self) { _ = try JSONDecoder().decode([UploadLedger.Saved].self, from: Data(damaged.utf8)) }
  }
}
