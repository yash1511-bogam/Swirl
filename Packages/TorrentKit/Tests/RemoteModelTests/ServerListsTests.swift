import Foundation
import RemoteKit
import Testing
import TorrentCore
import TorrentEngine
@testable import RemoteModel

/// More of a server's states and answers (ServerLists.swift): its categories, unfinished uploads, folders kept in step and
/// paired devices, as the bridge writes them (Engine+Categories.swift, Engine+Unfinished.swift, Engine+CloudManage.swift) and
/// RemoteKit answers `remote.devices`, with what a damaged or hostile server could send instead.
@Suite struct ServerListsTests {
  static let account = UUID(uuidString: "0E7A1B2C-0000-4000-8000-000000000001")!
  static let pair = UUID(uuidString: "5A5A5A5A-0000-4000-8000-000000000002")!
  static let device = UUID(uuidString: "D0D0D0D0-0000-4000-8000-000000000003")!
  static let transfer = String(repeating: "ab", count: 20)

  static func parse(_ text: String) throws -> JSONValue { try JSONValue(parsing: Data(text.utf8)) }

  // MARK: Categories

  @Test func categoriesWithTheirRulesCountsAndBatches() throws {
    let state = try Self.parse(
      """
      {"settings":{"version":1,"categories":[{"id":"films","name":"Films","place":{"folder":"/srv/Films"}},{"id":"films","name":"Twice"},
      {"name":"no id"},{"id":"books","name":"Books"}],"rules":[{"id":"r1","name":"","isEnabled":true,"category":"films","needsAll":true,
      "conditions":[]},{"id":"r2","name":"","isEnabled":true,"category":"gone","needsAll":true,"conditions":[]}],"fallback":"gone"},
      "counts":{"films":3,"books":-1,"music":"many"},
      "batches":[{"id":"b1","total":2,"done":5,"failures":{"x":"Can’t move\\u0007"},"isFinished":true,"wasCancelled":false,"canUndo":true,
      "movesFiles":true},{"total":1},{"id":"b1","total":1}],"waiting":[],"fromTheFuture":true}
      """)
    let categories = try RemoteStates.categories(state)
    #expect(categories.settings.categories.map(\.id) == ["films", "books"])
    #expect(categories.settings.categories.first?.place == .folder("/srv/Films"))
    // A rule for a category that's gone, and a fallback that's gone, are left out.
    #expect(categories.settings.rules.map(\.id) == ["r1"])
    #expect(categories.settings.fallback == nil)
    #expect(categories.counts == ["films": 3])
    #expect(categories.batches.count == 1)
    #expect(categories.batches.first?.done == 2)
    #expect(categories.batches.first?.failures == ["x": "Can’t move"])
    #expect(categories.batches.first?.canUndo == true)
    // Two counts and two batches couldn't be used.
    #expect(categories.unreadable == 4)
  }

  @Test func categoriesThatAreTooManyAreNotRead() throws {
    let many = (0...RemoteStates.maximumCategories).map { "{\"id\":\"c\($0)\",\"name\":\"C\($0)\"}" }.joined(separator: ",")
    #expect(throws: RemoteDecodingError.self) { try RemoteStates.categories(Self.parse("{\"settings\":{\"categories\":[\(many)]}}")) }
    let counts = (0...RemoteStates.maximumCategories).map { "\"c\($0)\":1" }.joined(separator: ",")
    #expect(throws: RemoteDecodingError.self) { try RemoteStates.categories(Self.parse("{\"counts\":{\(counts)}}")) }
    #expect(throws: RemoteDecodingError.self) { try RemoteStates.categories(Self.parse("{\"settings\":{\"categories\":{\"a\":1}}}")) }
    #expect(throws: RemoteDecodingError.self) { try RemoteStates.categories(Self.parse("[1,2]")) }
    #expect(throws: RemoteDecodingError.self) { try RemoteStates.categories(Self.parse("{\"batches\":\"all\"}")) }
    // Nothing at all is no categories.
    #expect(try RemoteStates.categories(Self.parse("{}")).settings.categories.isEmpty)
  }

  @Test func previewsOfRulesAndNames() throws {
    let preview = try RemoteStates.categoryPreview(
      Self.parse(
        """
        [{"id":"\(Self.transfer)","name":"Ubuntu","current":"films","proposed":"books","rule":"r1","isByTriedRule":true,"isUndecided":false,
        "changes":true},{"id":"../../etc","name":"Sneaky"},{"name":"no id"},7,{"id":"\(Self.transfer)","name":"Long","rule":"\(String(repeating: "r", count: 300))"}]
        """))
    #expect(preview.values.count == 2)
    #expect(preview.values.first?.proposed == "books")
    #expect(preview.values.first?.isByTriedRule == true)
    #expect(preview.values.first?.changes == true)
    // An id longer than any is no id.
    #expect(preview.values.last?.rule == nil)
    #expect(preview.unreadable == 3)
    let names = try RemoteStates.namePreview(Self.parse("{\"\(Self.transfer)\":\"Films/Ubuntu\",\"nonsense\":\"x\",\"\(Self.transfer.uppercased())\":5}"))
    #expect(names == [TorrentID(rawValue: Self.transfer): "Films/Ubuntu"])
    #expect(throws: RemoteDecodingError.self) { try RemoteStates.categoryPreview(Self.parse("{\"id\":1}")) }
    #expect(throws: RemoteDecodingError.self) { try RemoteStates.namePreview(Self.parse("[]")) }
  }

  // MARK: Unfinished uploads

  @Test func unfinishedUploadsByConnection() throws {
    let state = try Self.parse(
      """
      {"accounts":{"\(Self.account)":{"uploads":[{"id":"s3-aa","kind":"s3","path":"Films/One.mkv","name":"One.mkv","started":1700000000,
      "stored":-5,"isAtLeast":true,"expires":1700600000,"isSwirls":true,"isRemoving":true},{"id":"s3-aa","kind":"s3","path":"Twice"},
      {"kind":"s3","path":"no id"},{"id":"x","kind":"","path":"no kind"}],"isLooking":true,"isAsked":true,"isComplete":false,
      "problem":"The service is busy.\\u0007"},"not an account":{"uploads":[]},"\(UUID())":"nonsense"},"reviewing":"\(Self.account)"}
      """)
    let unfinished = try RemoteStates.unfinished(state)
    let account = try #require(unfinished.accounts[Self.account])
    #expect(account.uploads.count == 1)
    let upload = try #require(account.uploads.first)
    #expect(upload.id == "s3-aa")
    #expect(upload.stored == 0)
    #expect(upload.isAtLeast && upload.isSwirls && upload.isRemoving)
    #expect(upload.started == Date(timeIntervalSince1970: 1_700_000_000))
    #expect(account.isLooking && account.isAsked && !account.isComplete)
    #expect(account.problem == "The service is busy.")
    #expect(unfinished.accounts.count == 1)
    // Three uploads and two connections couldn't be used.
    #expect(unfinished.unreadable == 5)
  }

  @Test func unfinishedListsThatAreTooLong() throws {
    let many = (0...RemoteStates.maximumUnfinished).map { "{\"id\":\"u\($0)\",\"kind\":\"s3\",\"path\":\"p\"}" }.joined(separator: ",")
    let unfinished = try RemoteStates.unfinished(Self.parse("{\"accounts\":{\"\(Self.account)\":{\"uploads\":[\(many)]}}}"))
    // That connection alone is left out.
    #expect(unfinished.accounts.isEmpty)
    #expect(unfinished.unreadable == 1)
    let accounts = (0...RemoteStates.maximumAccounts).map { _ in "\"\(UUID())\":{}" }.joined(separator: ",")
    #expect(throws: RemoteDecodingError.self) { try RemoteStates.unfinished(Self.parse("{\"accounts\":{\(accounts)}}")) }
    #expect(throws: RemoteDecodingError.self) { try RemoteStates.unfinished(Self.parse("{\"accounts\":[]}")) }
    #expect(try RemoteStates.unfinished(Self.parse("{}")).accounts.isEmpty)
  }

  // MARK: Folders kept in step

  @Test func foldersKeptInStepWithTheirPlans() throws {
    let state = try Self.parse(
      """
      {"pairs":[{"id":"\(Self.pair)","folder":"/srv/Photos","name":"Photos","location":{"account":"\(Self.account)","path":"Backup"},
      "direction":"upload","replacesChanged":true,"mirrorsDeletions":false,"includesHidden":false,"schedule":"daily","lastRun":1700000000,
      "lastResult":"Copied 3 files.","lastFailed":false,"isRunning":true,"isPlanning":false,"deletesToTrash":true,
      "progress":{"done":9,"total":4,"bytes":-1,"totalBytes":100,"current":"a.jpg"},
      "plan":{"copies":[{"path":"a.jpg","explanation":"New","reason":null},{"explanation":"no path"}],"copyCount":1,"replacements":[],
      "replacementCount":2,"deletions":[],"deletionCount":0,"left":[{"path":"b.jpg","explanation":"Changed there","reason":"changedThere"}],
      "leftCount":40,"unchanged":12,"bytes":2048,"hasWork":true,"total":"To copy: 2 KB"}},
      {"id":"\(Self.pair)","folder":"/twice","direction":"upload","location":{"account":"\(Self.account)"}},
      {"id":"\(UUID())","direction":"upload","location":{"account":"\(Self.account)"}},
      {"id":"\(UUID())","folder":"/srv","direction":"upload","location":{"account":"not one"}}],
      "hasTrash":true,"directions":[{"id":"upload","title":"Up"}],"schedules":[]}
      """)
    let sync = try RemoteStates.sync(state)
    #expect(sync.pairs.count == 1)
    #expect(sync.hasTrash)
    let pair = try #require(sync.pairs.first)
    #expect(pair.folder == "/srv/Photos")
    #expect(pair.account == Self.account && pair.path == "Backup")
    #expect(pair.schedule == "daily" && pair.replacesChanged && pair.isRunning && pair.deletesToTrash)
    #expect(pair.progress?.done == 4)
    #expect(pair.progress?.bytes == 0)
    let plan = try #require(pair.plan)
    #expect(plan.copies.map(\.path) == ["a.jpg"])
    #expect(plan.left.first?.reason == "changedThere")
    // Counts that say less than what was sent are at least that many.
    #expect(plan.copyCount == 1 && plan.replacementCount == 2 && plan.leftCount == 40)
    #expect(plan.unchanged == 12 && plan.bytes == 2048 && plan.hasWork)
    #expect(sync.unreadable == 3)
  }

  @Test func damagedFoldersKeptInStep() throws {
    let many = (0...RemoteStates.maximumSyncPairs).map { _ in "{}" }.joined(separator: ",")
    #expect(throws: RemoteDecodingError.self) { try RemoteStates.sync(Self.parse("{\"pairs\":[\(many)]}")) }
    #expect(throws: RemoteDecodingError.self) { try RemoteStates.sync(Self.parse("{\"pairs\":{}}")) }
    #expect(throws: RemoteDecodingError.self) { try RemoteStates.sync(Self.parse("\"sync\"")) }
    // A plan whose steps are too many is no plan, and takes its pair with it.
    let steps = (0...RemoteStates.maximumPlanSteps).map { "{\"path\":\"f\($0)\"}" }.joined(separator: ",")
    let long = try RemoteStates.sync(
      Self.parse(
        "{\"pairs\":[{\"id\":\"\(Self.pair)\",\"folder\":\"/srv\",\"direction\":\"upload\",\"location\":{\"account\":\"\(Self.account)\"},\"plan\":{\"copies\":[\(steps)]}}]}"
      ))
    #expect(long.pairs.isEmpty && long.unreadable == 1)
  }

  // MARK: Paired devices

  @Test func pairedDevicesWithoutTheirKeys() throws {
    let list = try RemoteStates.devices(
      Self.parse(
        """
        [{"id":"\(Self.device)","name":"Anna’s\\nPhone\\u0007","system":"iOS 26","app":"Swirl 0.31","rights":"manage","paired":1700000000,
        "lastUsed":1700003600,"key":"abc","isConnected":true,"isThis":true},{"id":"\(Self.device)","name":"Twice","rights":"look"},
        {"id":"\(UUID())","name":"Odd","rights":"everything"},{"name":"no id","rights":"look"},
        {"id":"\(UUID())","name":"\(String(repeating: "n", count: 200))","rights":"look"}]
        """))
    #expect(list.values.count == 2)
    let anna = try #require(list.values.first)
    #expect(anna.name == "Anna’sPhone")
    #expect(anna.rights == .manage && anna.isConnected && anna.isThis)
    #expect(anna.lastUsed == Date(timeIntervalSince1970: 1_700_003_600))
    #expect(list.values.last?.name.count == 64)
    #expect(list.unreadable == 3)
    let many = (0...RemoteStates.maximumDevices).map { _ in "{}" }.joined(separator: ",")
    #expect(throws: RemoteDecodingError.self) { try RemoteStates.devices(Self.parse("[\(many)]")) }
    #expect(throws: RemoteDecodingError.self) { try RemoteStates.devices(Self.parse("{\"devices\":[]}")) }
  }

  // MARK: Noise

  @Test func noiseNeverCrashes() throws {
    let noise = ["null", "true", "0", "-1e308", "\"x\"", "[]", "[[[[]]]]", "{\"accounts\":{\"\(Self.account)\":{\"uploads\":{\"a\":1}}}}",
      "{\"settings\":7}", "{\"pairs\":[{\"plan\":[]}]}", "{\"batches\":[{\"id\":5}]}", "[{\"id\":true,\"rights\":null}]"]
    for text in noise {
      let value = try Self.parse(text)
      _ = try? RemoteStates.categories(value)
      _ = try? RemoteStates.unfinished(value)
      _ = try? RemoteStates.sync(value)
      _ = try? RemoteStates.devices(value)
      _ = try? RemoteStates.categoryPreview(value)
      _ = try? RemoteStates.namePreview(value)
    }
  }
}
