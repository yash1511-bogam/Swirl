import Foundation
import Testing

/// Android has one log for every app, so the stand-in for Apple's Logger leaves out what Apple's would. `AndroidLogMessage.swift`
/// is a link to its `LogMessage`, so these run on a Mac against the same code the phones get.
@Suite("Android's log")
struct AndroidLogTests {
  let name = "Holiday Film.mkv"
  let link = URL(string: "https://tracker.example/announce?passkey=hunter2")!

  @Test func textIsLeftOutUnlessItsPublic() {
    let message: LogMessage = "Added \(name) from \(link) with \(String(describing: link), privacy: .private)"
    #expect(message.text == "Added <private> from <private> with <private>")
    #expect((("Added \(name, privacy: .public)") as LogMessage).text == "Added Holiday Film.mkv")
    #expect((("\(name, privacy: .sensitive)") as LogMessage).text == "<private>")
    #expect((("Just words") as LogMessage).text == "Just words")
  }

  @Test func numbersAndTruthAreShownUnlessPrivate() {
    let port = 6881, ratio = 1.5, isNew = true
    #expect((("Port \(port), ratio \(ratio), new \(isNew)") as LogMessage).text == "Port 6881, ratio 1.5, new true")
    #expect((("Port \(UInt16(6881), privacy: .public)") as LogMessage).text == "Port 6881")
    #expect((("Port \(port, privacy: .private)") as LogMessage).text == "Port <private>")
    #expect((("\(isNew, privacy: .private) \(ratio, privacy: .sensitive)") as LogMessage).text == "<private> <private>")
  }

  /// Errors can name a file or a server, so they're text.
  @Test func errorsAreText() {
    struct Problem: Error { let path = "/Users/someone/Downloads/Holiday Film.mkv" }
    let problem: any Error = Problem()
    #expect((("Failed: \(problem)") as LogMessage).text == "Failed: <private>")
    #expect((("Failed: \(problem, privacy: .public)") as LogMessage).text.contains("Holiday Film"))
  }

  /// The same value gives the same hash while the app runs, so lines about one torrent belong together, and the hash says nothing
  /// of the value.
  @Test func aHashTellsValuesApartWithoutShowingThem() throws {
    func hashed(_ value: String) -> String { (("\(value, privacy: .private(mask: .hash))") as LogMessage).text }
    let first = hashed(name), again = hashed(name), other = hashed("Another Film.mkv")
    #expect(first == again)
    #expect(first != other)
    #expect(!first.contains("Holiday"))
    let match = try #require(first.wholeMatch(of: /<mask\.hash: '([0-9a-f]{16})'>/))
    #expect(match.1.count == 16)
    #expect((("\(UInt16(6881), privacy: .private(mask: .hash))") as LogMessage).text.hasPrefix("<mask.hash: '"))
    #expect((("\(name, privacy: .private(mask: .none))") as LogMessage).text == "<private>")
  }
}
