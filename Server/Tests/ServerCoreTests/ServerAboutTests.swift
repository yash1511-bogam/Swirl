import Foundation
import Testing

@testable import ServerCore

/// What Swirl Server says about itself in a diagnostics report (ServerAbout.swift).
@Suite("The server in its diagnostics report", .timeLimit(.minutes(1)))
struct ServerAboutTests {
  @Test func describesTheComputerWithoutItsName() {
    let about = ServerAbout.arguments(version: "1.4.2", kernel: "6.8.0-45-generic", architecture: "arm64", memory: 4 << 30, cores: 4)
    #expect(about == ["app": "Swirl Server 1.4.2", "system": "Linux 6.8.0-45-generic", "device": "server, arm64, 4 GB memory, 4 cores"])
    #expect(ServerAbout.arguments(version: "1", kernel: nil, architecture: "x86_64", memory: 0, cores: 0)["system"] == "Linux")
    #expect(ServerAbout.arguments(version: "1", kernel: "", architecture: "x86_64", memory: 0, cores: 0)["device"] == "server, x86_64, 0 GB memory, 1 cores")
  }

  @Test func keepsOnlyPlainSignsOfWhatTheKernelSays() {
    let odd = ServerAbout.arguments(version: "1\n2", kernel: "6.1\n; rm -rf / <b>" + String(repeating: "x", count: 500), architecture: "arm64", memory: 0, cores: 1)
    let system = odd["system"] ?? ""
    #expect(system.hasPrefix("Linux 6.1rm-rfb"))
    #expect(system.count == "Linux ".count + 64)
    #expect(odd["app"] == "Swirl Server 12")
  }

  @Test func fillsInOnlyWhatsMissing() throws {
    let about = ["app": "Swirl Server 1", "system": "Linux", "device": "server"]
    let filled = ServerAbout.filling(Data(#"{"app":"","extra":1}"#.utf8), with: about)
    let object = try #require(try JSONSerialization.jsonObject(with: filled) as? [String: Any])
    #expect(object["app"] as? String == "Swirl Server 1")
    #expect(object["system"] as? String == "Linux")
    #expect((object["extra"] as? NSNumber)?.intValue == 1)
    // What Android's app says about itself stays.
    let given = ServerAbout.filling(Data(#"{"app":"Swirl 2 (Android)"}"#.utf8), with: about)
    #expect((try JSONSerialization.jsonObject(with: given) as? [String: Any])?["app"] as? String == "Swirl 2 (Android)")
    let broken = Data("not json".utf8)
    #expect(ServerAbout.filling(broken, with: about) == broken)
  }
}
