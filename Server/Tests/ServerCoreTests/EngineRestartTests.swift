import Foundation
import Testing

@testable import ServerCore

/// Starting a person's engine again after a restore (EngineRestart.swift): when it does, when it waits for the next start and
/// why, and what the answer then says.
@Suite("Starting again after a restore", .timeLimit(.minutes(1)))
struct EngineRestartTests {
  private func object(_ data: Data) throws -> [String: Any] {
    try #require(try JSONSerialization.jsonObject(with: data) as? [String: Any])
  }

  @Test("It starts again only when something waits, the server doesn't stop and nothing would be cut off")
  func decisions() {
    #expect(EngineRestart.decide(waits: false, isStopping: true, isRunning: false, work: "backup", calls: ["torrent.create"]) == .nothing)
    #expect(EngineRestart.decide(waits: true, isStopping: false, isRunning: true, work: nil, calls: []) == .restart)
    // Short calls, such as the details a page asks for every two seconds, are answered before the engine stops.
    #expect(EngineRestart.decide(waits: true, isStopping: false, isRunning: true, work: nil, calls: ["torrent.details", "settings.get"]) == .restart)
    #expect(EngineRestart.decide(waits: true, isStopping: true, isRunning: true, work: nil, calls: []) == .later(.stopping))
    #expect(EngineRestart.decide(waits: true, isStopping: false, isRunning: false, work: nil, calls: []) == .later(.notRunning))
    // A restore that finishes while the engine starts again already goes in with that start, which only stops it after it answered.
    #expect(EngineRestart.decide(waits: true, isStopping: false, isRestarting: true, isRunning: false, work: nil, calls: []) == .underWay)
    #expect(EngineRestart.decide(waits: true, isStopping: false, isRestarting: true, isRunning: true, work: "automatic", calls: ["import.run"]) == .underWay)
    #expect(EngineRestart.decide(waits: true, isStopping: true, isRestarting: true, isRunning: false, work: nil, calls: []) == .later(.stopping))
    #expect(EngineRestart.decide(waits: false, isStopping: false, isRestarting: true, isRunning: false, work: nil, calls: []) == .nothing)
    #expect(EngineRestart.decide(waits: true, isStopping: false, isRunning: true, work: "automatic", calls: []) == .later(.busy))
    for method in ["torrent.create", "backup.create", "backup.export", "backup.repair", "import.run", "sync.run", "cloud.upload"] {
      #expect(EngineRestart.decide(waits: true, isStopping: false, isRunning: true, work: nil, calls: ["torrent.details", method]) == .later(.busy), "\(method)")
    }
    #expect(EngineRestart.afterwards == ["backup.restore", "import.run"])
  }

  @Test("A restore's summary and the backups' state say whether something waits")
  func facts() {
    #expect(EngineRestart.waits(Data(#"{"ok":{"connections":0,"needsRestart":true}}"#.utf8)))
    #expect(!EngineRestart.waits(Data(#"{"ok":{"connections":0,"needsRestart":false}}"#.utf8)))
    #expect(!EngineRestart.waits(Data(#"{"ok":{"added":3}}"#.utf8)))
    #expect(!EngineRestart.waits(Data(#"{"error":{"code":"forbiddenFolder","message":"…"}}"#.utf8)))
    #expect(!EngineRestart.succeeded(Data(#"{"error":{"code":"busy","message":"…"}}"#.utf8)))
    #expect(EngineRestart.succeeded(Data(#"{"ok":{}}"#.utf8)))
    let idle = EngineRestart.backupFacts(Data(#"{"ok":{"copies":[],"waitsForRestart":true,"folder":"/srv"}}"#.utf8))
    #expect(idle.waits && idle.work == nil)
    let busy = EngineRestart.backupFacts(Data(#"{"ok":{"work":{"kind":"automatic","stage":"writing"},"waitsForRestart":false}}"#.utf8))
    #expect(!busy.waits && busy.work == "automatic")
    // An engine that isn't running, or answers something else, leaves nothing to decide by.
    let none = EngineRestart.backupFacts(Data(#"{"error":{"code":"notRunning","message":"…"}}"#.utf8))
    #expect(!none.waits && none.work == nil)
    #expect(EngineRestart.backupFacts(Data("not JSON".utf8)).waits == false)
  }

  @Test("The answer says that it starts again, or why the settings and feeds wait for the next start")
  func answers() throws {
    let summary = Data(#"{"ok":{"transfers":{"added":2,"problems":[]},"connections":1,"needsRestart":true}}"#.utf8)
    let now = try object(EngineRestart.answer(summary, .restart))["ok"] as? [String: Any]
    #expect(now?["restarts"] as? Bool == true)
    #expect(now?["needsRestart"] as? Bool == false)
    #expect(now?["restartLater"] == nil)
    #expect(now?["connections"] as? Int == 1)
    #expect((now?["transfers"] as? [String: Any])?["added"] as? Int == 2)
    for delay in EngineRestart.Delay.allCases {
      let later = try object(EngineRestart.answer(summary, .later(delay)))["ok"] as? [String: Any]
      #expect(later?["restarts"] as? Bool == false)
      #expect(later?["needsRestart"] as? Bool == true)
      #expect(later?["restartLater"] as? String == delay.rawValue)
    }
    // A restore that a start under way takes along says so, and that it starts again.
    let underWay = try object(EngineRestart.answer(summary, .underWay))["ok"] as? [String: Any]
    #expect(underWay?["restarts"] as? Bool == true && underWay?["restartUnderWay"] as? Bool == true)
    #expect(underWay?["needsRestart"] as? Bool == false && underWay?["restartLater"] == nil)
    // An import's report has no member for it until something waits.
    let report = Data(#"{"ok":{"added":1,"ids":["a"]}}"#.utf8)
    #expect(EngineRestart.answer(report, .nothing) == report)
    #expect(try (object(EngineRestart.answer(report, .restart))["ok"] as? [String: Any])?["restarts"] as? Bool == true)
    // What failed, or isn't an object, goes back as it came.
    let failure = Data(#"{"error":{"code":"needsPassword","message":"…"}}"#.utf8)
    #expect(EngineRestart.answer(failure, .restart) == failure)
    let odd = Data(#"{"ok":[1,2]}"#.utf8)
    #expect(EngineRestart.answer(odd, .restart) == odd)
    #expect(EngineRestart.answer(Data(), .restart) == Data())
  }
}
