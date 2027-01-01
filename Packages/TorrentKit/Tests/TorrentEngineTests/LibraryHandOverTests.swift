#if os(Android)
import Android
#elseif os(Linux)
import Glibc
#else
import Darwin
#endif
import Foundation
import Testing

@testable import TorrentEngine

/// One library, one process: the Mac's app and its background part never run the same library at once, an app that opens
/// always gets it, and a holder that ends, however it ends, leaves it free. Each wait here ends because of something the test does,
/// or is for a holder that never lets go, so nothing depends on the machine's speed.
@Suite("One library, one process", .timeLimit(.minutes(2)))
struct LibraryHandOverTests {
  static func folder(_ name: String) throws -> URL {
    let root = FileManager.default.temporaryDirectory.appending(path: "SwirlLibraryLock-\(name)-\(UUID().uuidString)", directoryHint: .isDirectory)
    try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    return root
  }

  /// Waits that are over at once, for holders that never let go.
  static let brief = LibraryHandOver.Patience(quiet: 0, handOver: 0.05, ending: 0.05, killed: 0.05, appLock: 0.05, pause: 0.01)

  /// Writes into the lock's file in place, as a damaged or strange note would be, while the lock stays held.
  static func overwrite(_ lock: FolderLock, with data: Data) throws {
    let handle = try FileHandle(forWritingTo: lock.url)
    defer { try? handle.close() }
    try handle.truncate(atOffset: 0)
    try handle.write(contentsOf: data)
  }

  // MARK: The lock

  @Test func onlyOneHolderAtATime() throws {
    let folder = try Self.folder("One")
    defer { try? FileManager.default.removeItem(at: folder) }
    let first = try #require(try FolderLock.take("Library.lock", in: folder, as: .app))
    #expect(try FolderLock.take("Library.lock", in: folder, as: .background) == nil)
    #expect(FolderLock.isHeld("Library.lock", in: folder))
    first.release()
    #expect(!first.isHolding)
    #expect(!FolderLock.isHeld("Library.lock", in: folder))
    let second = try #require(try FolderLock.take("Library.lock", in: folder, as: .background))
    #expect(second.isHolding)
  }

  /// A holder that crashed closed nothing itself: the system did. Dropping the lock is the same.
  @Test func aHolderThatEndsLeavesItFree() throws {
    let folder = try Self.folder("Ends")
    defer { try? FileManager.default.removeItem(at: folder) }
    var holder = try FolderLock.take("Library.lock", in: folder, as: .background)
    #expect(holder != nil)
    #expect(FolderLock.isHeld("Library.lock", in: folder))
    holder = nil
    #expect(!FolderLock.isHeld("Library.lock", in: folder))
    #expect(try FolderLock.take("Library.lock", in: folder, as: .app) != nil)
  }

  @Test func lookingDoesntTakeIt() throws {
    let folder = try Self.folder("Looking")
    defer { try? FileManager.default.removeItem(at: folder) }
    // Nobody has made it yet.
    #expect(!FolderLock.isHeld("Library.lock", in: folder))
    #expect(FolderLock.note("Library.lock", in: folder) == nil)
    #expect(!FileManager.default.fileExists(atPath: folder.appending(path: "Library.lock").path))
    let lock = try #require(try FolderLock.take("Library.lock", in: folder, as: .app))
    for _ in 0..<3 { #expect(FolderLock.isHeld("Library.lock", in: folder)) }
    #expect(lock.isHolding)
  }

  @Test func aWaitEndsWhenTheHolderLetsGo() async throws {
    let folder = try Self.folder("Wait")
    defer { try? FileManager.default.removeItem(at: folder) }
    let holder = try #require(try FolderLock.take("Library.lock", in: folder, as: .app))
    let waiting = Task { try await FolderLock.wait(for: "Library.lock", in: folder, as: .background) }
    holder.release()
    let lock = try await waiting.value
    #expect(FolderLock.note("Library.lock", in: folder)?.holder == .background)
    #expect(lock.isHolding)
  }

  @Test func aTimedTakeGivesUpOnAHolderThatStays() throws {
    let folder = try Self.folder("Stays")
    defer { try? FileManager.default.removeItem(at: folder) }
    let holder = try #require(try FolderLock.take("Library.lock", in: folder, as: .app))
    #expect(try FolderLock.take("Library.lock", in: folder, as: .background, within: 0.05, every: 0.01) == nil)
    #expect(holder.isHolding)
    holder.release()
    #expect(try FolderLock.take("Library.lock", in: folder, as: .background, within: 0.05, every: 0.01) != nil)
  }

  // MARK: Notes

  @Test func theNoteSaysWhoHoldsIt() throws {
    let folder = try Self.folder("Note")
    defer { try? FileManager.default.removeItem(at: folder) }
    let before = Date.now.addingTimeInterval(-1)
    let lock = try #require(try FolderLock.take("Library.lock", in: folder, as: .background))
    let note = try #require(FolderLock.note("Library.lock", in: folder))
    #expect(note.holder == .background)
    #expect(note.process == getpid())
    #expect(note.since >= before)
    // What's left in the file says nothing once nobody holds the lock.
    lock.release()
    #expect(FolderLock.note("Library.lock", in: folder) == nil)
    let next = try #require(try FolderLock.take("Library.lock", in: folder, as: .app))
    #expect(FolderLock.note("Library.lock", in: folder)?.holder == .app)
    #expect(next.isHolding)
  }

  /// The file may be damaged, or written by something else: whatever isn't a plain note is no note.
  @Test func damagedNotesAreNoNotes() throws {
    let folder = try Self.folder("Damaged")
    defer { try? FileManager.default.removeItem(at: folder) }
    let lock = try #require(try FolderLock.take("Library.lock", in: folder, as: .background))
    let now = Date.now.timeIntervalSinceReferenceDate
    let padded: String = #"{"holder":"background","process":4242,"since":\#(now),"padding":""# + String(repeating: "x", count: 600) + #""}"#
    let damaged: [Data] = [
      Data(),
      Data([0xFF, 0xFE, 0x00, 0x7B]),
      Data("{".utf8),
      Data("null".utf8),
      Data("[]".utf8),
      Data(#"{"holder":"background"}"#.utf8),
      Data(#"{"holder":"someone","process":4242,"since":\#(now)}"#.utf8),
      Data(#"{"holder":"background","process":"4242","since":\#(now)}"#.utf8),
      Data(#"{"holder":"background","process":0,"since":\#(now)}"#.utf8),
      Data(#"{"holder":"background","process":1,"since":\#(now)}"#.utf8),
      Data(#"{"holder":"background","process":-7,"since":\#(now)}"#.utf8),
      Data(#"{"holder":"background","process":99999999999,"since":\#(now)}"#.utf8),
      Data(#"{"holder":"background","process":4242,"since":"yesterday"}"#.utf8),
      Data(#"{"holder":"background","process":4242,"since":1e999}"#.utf8),
      // Larger than any note, however well formed.
      Data(padded.utf8),
    ]
    for data in damaged {
      try Self.overwrite(lock, with: data)
      #expect(FolderLock.note("Library.lock", in: folder) == nil, "\(String(decoding: data, as: UTF8.self))")
    }
    try Self.overwrite(lock, with: Data(#"{"holder":"background","process":4242,"since":\#(now)}"#.utf8))
    #expect(FolderLock.note("Library.lock", in: folder)?.process == 4242)
    #expect(lock.isHolding)
  }

  /// A link in place of the lock's file could lead anywhere, so it isn't followed.
  @Test func aLinkIsNotFollowed() throws {
    let folder = try Self.folder("Link")
    defer { try? FileManager.default.removeItem(at: folder) }
    let elsewhere = folder.appending(path: "Elsewhere.txt")
    try Data("keep".utf8).write(to: elsewhere)
    try FileManager.default.createSymbolicLink(at: folder.appending(path: "Library.lock"), withDestinationURL: elsewhere)
    #expect(throws: FolderLock.Failure.self) { try FolderLock.take("Library.lock", in: folder, as: .app) }
    #expect(!FolderLock.isHeld("Library.lock", in: folder))
    #expect(try Data(contentsOf: elsewhere) == Data("keep".utf8))
  }

  // MARK: The app and the background part

  @Test func anAppGetsAFreeLibraryAtOnce() throws {
    let folder = try Self.folder("Free")
    defer { try? FileManager.default.removeItem(at: folder) }
    var asked = 0, shown: [LibraryHandOver.Waiting] = []
    let opening = try LibraryHandOver.claimForApp(in: folder, patience: Self.brief, ask: { asked += 1 }, waiting: { shown.append($0) }, end: { _, _ in })
    guard case .ready(let claim) = opening else { Issue.record("Not ready: \(opening)"); return }
    #expect(asked == 0)
    #expect(shown.isEmpty)
    #expect(LibraryHandOver.appIsOpen(in: folder))
    #expect(FolderLock.note(LibraryHandOver.libraryLock, in: folder)?.holder == .app)
    #expect(claim.app.isHolding && claim.library.isHolding)
  }

  @Test func theBackgroundPartGivesItBackWhenAsked() throws {
    let folder = try Self.folder("Asked")
    defer { try? FileManager.default.removeItem(at: folder) }
    var background = try FolderLock.take(LibraryHandOver.libraryLock, in: folder, as: .background)
    #expect(background != nil)
    var asked = 0, shown: [LibraryHandOver.Waiting] = []
    // What the background part does when it hears the request: it saves, and lets go.
    let opening = try LibraryHandOver.claimForApp(
      in: folder, patience: Self.brief,
      ask: {
        asked += 1
        background = nil
      }, waiting: { shown.append($0) }, end: { _, _ in Issue.record("Nothing should be ended") })
    guard case .ready(let claim) = opening else { Issue.record("Not ready: \(opening)"); return }
    #expect(asked == 1)
    #expect(shown.isEmpty)
    #expect(FolderLock.note(LibraryHandOver.libraryLock, in: folder)?.holder == .app)
    #expect(claim.library.isHolding)
  }

  /// Saving can take a while: the app says that it waits, and gets the library as soon as it's given back.
  @Test func aSlowHandOverIsShownAndThenFinishes() throws {
    let folder = try Self.folder("Slow")
    defer { try? FileManager.default.removeItem(at: folder) }
    var background = try FolderLock.take(LibraryHandOver.libraryLock, in: folder, as: .background)
    #expect(background != nil)
    var shown: [LibraryHandOver.Waiting] = []
    let patience = LibraryHandOver.Patience(quiet: 0, handOver: 60, ending: 0.05, killed: 0.05, appLock: 0.05, pause: 0.01)
    let opening = try LibraryHandOver.claimForApp(
      in: folder, patience: patience, ask: {},
      waiting: { stage in
        shown.append(stage)
        // Done saving only now, after the app showed that it waits.
        background = nil
      }, end: { _, _ in Issue.record("Nothing should be ended") })
    guard case .ready(let claim) = opening else { Issue.record("Not ready: \(opening)"); return }
    #expect(shown == [.handingOver])
    #expect(claim.library.isHolding)
  }

  /// A background part that hangs is told to end, then ended at once; what it hadn't saved is found again at the next start.
  @Test func aBackgroundPartThatDoesntAnswerIsEnded() throws {
    let folder = try Self.folder("Hangs")
    defer { try? FileManager.default.removeItem(at: folder) }
    var background = try FolderLock.take(LibraryHandOver.libraryLock, in: folder, as: .background)
    // Another process, as it really is. This test only listens for the signals.
    background?.writeNote(FolderLock.Note(holder: .background, process: 424_242, since: .now))
    var signals: [Int32] = [], shown: [LibraryHandOver.Waiting] = []
    let opening = try LibraryHandOver.claimForApp(
      in: folder, patience: Self.brief, ask: {}, waiting: { shown.append($0) },
      end: { process, signal in
        #expect(process == 424_242)
        signals.append(signal)
        // It only goes when it's made to.
        if signal == SIGKILL { background = nil }
      })
    guard case .ready(let claim) = opening else { Issue.record("Not ready: \(opening)"); return }
    #expect(signals == [SIGTERM, SIGKILL])
    #expect(shown == [.handingOver, .ending])
    #expect(claim.library.isHolding)
  }

  /// Another app's library is someone's window: it's never ended, and this app lets go of its own lock again.
  @Test func anAppHolderIsNeverEnded() throws {
    let folder = try Self.folder("AppHolder")
    defer { try? FileManager.default.removeItem(at: folder) }
    let other = try #require(try FolderLock.take(LibraryHandOver.libraryLock, in: folder, as: .app))
    other.writeNote(FolderLock.Note(holder: .app, process: 424_242, since: .now))
    let opening = try LibraryHandOver.claimForApp(in: folder, patience: Self.brief, ask: {}, waiting: { _ in }, end: { _, _ in Issue.record("An app was ended") })
    guard case .busy(let note) = opening else { Issue.record("Not busy: \(opening)"); return }
    #expect(note?.holder == .app)
    #expect(other.isHolding)
    #expect(!LibraryHandOver.appIsOpen(in: folder))
  }

  /// This process is never told to end, whatever a note says.
  @Test func itNeverEndsItself() throws {
    let folder = try Self.folder("Itself")
    defer { try? FileManager.default.removeItem(at: folder) }
    let background = try #require(try FolderLock.take(LibraryHandOver.libraryLock, in: folder, as: .background))
    let opening = try LibraryHandOver.claimForApp(in: folder, patience: Self.brief, ask: {}, waiting: { _ in }, end: { _, _ in Issue.record("Itself was ended") })
    guard case .busy(let note) = opening else { Issue.record("Not busy: \(opening)"); return }
    #expect(note?.process == getpid())
    #expect(background.isHolding)
  }

  @Test func aSecondAppIsToldThatOneIsOpen() throws {
    let folder = try Self.folder("Second")
    defer { try? FileManager.default.removeItem(at: folder) }
    let first = try LibraryHandOver.claimForApp(in: folder, patience: Self.brief, ask: {}, waiting: { _ in }, end: { _, _ in })
    guard case .ready(let claim) = first else { Issue.record("Not ready: \(first)"); return }
    var asked = 0
    let second = try LibraryHandOver.claimForApp(in: folder, patience: Self.brief, ask: { asked += 1 }, waiting: { _ in }, end: { _, _ in })
    guard case .anotherApp(let note) = second else { Issue.record("Not another app: \(second)"); return }
    #expect(note?.holder == .app)
    #expect(asked == 0)
    #expect(claim.library.isHolding)
  }

  @Test func theBackgroundPartWaitsForTheAppToQuit() async throws {
    let folder = try Self.folder("Quit")
    defer { try? FileManager.default.removeItem(at: folder) }
    let opening = try LibraryHandOver.claimForApp(in: folder, patience: Self.brief, ask: {}, waiting: { _ in }, end: { _, _ in })
    guard case .ready(let claim) = opening else { Issue.record("Not ready: \(opening)"); return }
    let background = Task { try await LibraryHandOver.claimForBackground(in: folder) }
    // The app quits: the system lets go of both its locks.
    claim.library.release()
    claim.app.release()
    let library = try await background.value
    #expect(FolderLock.note(LibraryHandOver.libraryLock, in: folder)?.holder == .background)
    #expect(!LibraryHandOver.appIsOpen(in: folder))
    #expect(library.isHolding)
  }

  /// The background part learns of an open app from its lock, so a request it missed changes nothing.
  @Test func anOpenAppIsKnownWithoutARequest() throws {
    let folder = try Self.folder("Known")
    defer { try? FileManager.default.removeItem(at: folder) }
    #expect(!LibraryHandOver.appIsOpen(in: folder))
    let app = try #require(try FolderLock.take(LibraryHandOver.appLock, in: folder, as: .app))
    #expect(LibraryHandOver.appIsOpen(in: folder))
    app.release()
    #expect(!LibraryHandOver.appIsOpen(in: folder))
  }
}
