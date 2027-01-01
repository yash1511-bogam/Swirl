import Foundation
import Testing

@testable import RemoteKit

/// What leaves the server named like a secret (Redaction.swift): a flag that says whether one is saved goes through, at any
/// depth, so that the apps can show "saved"; every other kind of value is taken out.
@Suite("Flags of saved secrets from afar")
struct RedactionFlagTests {
  @Test func aSavedPasswordIsSaidButNeverSent() {
    let account: JSONValue = [
      "id": "a", "password": "hunter2", "passwordHint": 12, "secretKey": ["nested": "x"], "privateKey": ["-----BEGIN"], "apiKey": .null,
      "ssh": ["jump": ["host": "bastion.example.org", "hasUsername": true, "hasPassword": true, "hasKey": false, "password": "correct horse"]],
      "accessToken": false,
    ]
    let scrubbed = Redaction.scrub(account)
    for name in ["password", "passwordHint", "secretKey", "privateKey", "apiKey"] { #expect(scrubbed[name] == nil, "\(name)") }
    #expect(scrubbed["id"] == "a")
    #expect(scrubbed["accessToken"] == false)
    let jump = scrubbed["ssh"]?["jump"]
    #expect(jump?["hasPassword"] == true)
    #expect(jump?["hasUsername"] == true && jump?["hasKey"] == false)
    #expect(jump?["password"] == nil)
    #expect(jump?["host"] == "bastion.example.org")
    #expect(!String(decoding: scrubbed.serialized, as: UTF8.self).contains("correct horse"))
  }

  @Test func theAppsSeeThatTheJumpServersPasswordIsSaved() throws {
    let id = UUID()
    let state: JSONValue = [
      "accounts": [
        [
          "id": .string(id.uuidString), "provider": "sftp", "name": "NAS",
          "ssh": ["jump": ["host": "bastion.example.org", "port": "2222", "hasUsername": true, "hasPassword": true, "password": "correct horse"]],
        ]
      ]
    ]
    let saved = try #require(RemoteConnectionForm.Saved(id, in: Redaction.scrub(state)))
    #expect(saved.jump == RemoteConnectionForm.SavedJump(host: "bastion.example.org", port: "2222", hasUsername: true, hasPassword: true, hasKey: false))
  }

  @Test func textNamedLikeAPasswordStaysOutInLists() {
    let list: JSONValue = [["password": "hunter2", "hasPassword": true], ["passphrase": "a b c"], ["cookie": .array([true])]]
    let scrubbed = Redaction.scrub(list)
    #expect(scrubbed == [["hasPassword": true], [:], [:]])
    #expect(!String(decoding: scrubbed.serialized, as: UTF8.self).contains("hunter2"))
  }
}
