import Foundation
import Synchronization

/// What a transfer knows about its category, saved with it. Each part is read on its own, so that nothing here can make
/// a transfer unreadable.
struct TransferCategoryState: Codable, Sendable, Hashable {
  var id: String?
  /// The rules couldn't tell before its files were known, and are asked again then.
  var isUndecided: Bool?
  var source: TransferSource?
  /// The person chose its place, so the category doesn't change it.
  var placeIsChosen: Bool?
  /// Where its files go once they're finished, when they download into a folder for unfinished files.
  var finalFolder: String?
  /// What happens once it's finished, and how far that got.
  var afterwards: AfterwardsState?
  /// The person's own choice of files, which skipping leaves alone.
  var keepsFiles: Bool?

  init() {}

  init(from decoder: any Decoder) throws {
    guard let c = try? decoder.container(keyedBy: CodingKeys.self) else { return }
    id = try? c.decodeIfPresent(String.self, forKey: .id)
    isUndecided = try? c.decodeIfPresent(Bool.self, forKey: .isUndecided)
    source = try? c.decodeIfPresent(TransferSource.self, forKey: .source)
    placeIsChosen = try? c.decodeIfPresent(Bool.self, forKey: .placeIsChosen)
    finalFolder = try? c.decodeIfPresent(String.self, forKey: .finalFolder)
    afterwards = try? c.decodeIfPresent(AfterwardsState.self, forKey: .afterwards)
    keepsFiles = try? c.decodeIfPresent(Bool.self, forKey: .keepsFiles)
  }

  private enum CodingKeys: String, CodingKey { case id, isUndecided, source, placeIsChosen, finalFolder, afterwards, keepsFiles }

  var isEmpty: Bool { id == nil && isUndecided == nil && finalFolder == nil && afterwards == nil }
}

/// One thing that happens once a transfer is finished, in the order of `AfterwardsActions`.
enum AfterwardsStep: Codable, Sendable, Hashable {
  case rename(String)
  case move(String)
  case unpack(UnpackPlace)
  case copyToCloud(String)
  case notify
  case automation(String)

  var kind: AfterwardsStatus.Step {
    switch self {
    case .rename: .rename
    case .move: .move
    case .unpack: .unpack
    case .copyToCloud: .copyToCloud
    case .notify: .notify
    case .automation: .automation
    }
  }

  /// Whether the app does it, rather than the engine.
  var isTheApps: Bool {
    switch self {
    case .copyToCloud, .notify, .automation: true
    case .rename, .move, .unpack: false
    }
  }

  init(from decoder: any Decoder) throws {
    let c = try decoder.container(keyedBy: CodingKeys.self)
    switch try c.decode(String.self, forKey: .step) {
    case "rename": self = .rename(try c.decode(String.self, forKey: .value))
    case "move": self = .move(try c.decode(String.self, forKey: .value))
    case "unpack": self = .unpack(try c.decode(UnpackPlace.self, forKey: .place))
    case "copyToCloud": self = .copyToCloud(try c.decode(String.self, forKey: .value))
    case "notify": self = .notify
    case "automation": self = .automation(try c.decode(String.self, forKey: .value))
    case let other: throw DecodingError.dataCorruptedError(forKey: .step, in: c, debugDescription: "Unknown step \(other)")
    }
  }

  func encode(to encoder: any Encoder) throws {
    var c = encoder.container(keyedBy: CodingKeys.self)
    try c.encode(kind.rawValue, forKey: .step)
    switch self {
    case .rename(let value), .move(let value), .copyToCloud(let value), .automation(let value): try c.encode(value, forKey: .value)
    case .unpack(let place): try c.encode(place, forKey: .place)
    case .notify: break
    }
  }

  private enum CodingKeys: String, CodingKey { case step, value, place }
}

/// How far what happens after finishing got. Saved with the transfer after every step.
struct AfterwardsState: Codable, Sendable, Hashable {
  var steps: [AfterwardsStep] = []
  /// The step that's next, or `steps.count` once all are done.
  var next = 0
  /// What was done, in words, for the person.
  var done: [String] = []
  var problems: [String] = []
  /// The files of it that were unpacked already, by index.
  var unpacked: [Int] = []
  /// Where an archive is being unpacked to first, so that what an interruption left there goes.
  var work: String?
  /// The app took the step that's next, such as a copy to the cloud that's under way.
  var isHandedOver: Bool?

  /// Every place that reads `steps[next]` asks this first, so a `next` outside the steps never reads past them.
  var isComplete: Bool { !steps.indices.contains(next) }

  init(steps: [AfterwardsStep]) { self.steps = steps }

  init(from decoder: any Decoder) throws {
    let c = try decoder.container(keyedBy: CodingKeys.self)
    // A step a later version added can't be done here, and is left out. What's next is counted in the steps as they were
    // saved, so that nothing is done twice or skipped, and it's never before the first one, whatever the saved state says.
    let saved = try c.decodeIfPresent([Lenient<AfterwardsStep>].self, forKey: .steps) ?? []
    steps = saved.compactMap(\.value)
    let savedNext = max((try? c.decodeIfPresent(Int.self, forKey: .next)) ?? 0, 0)
    next = saved.prefix(savedNext).filter { $0.value != nil }.count
    done = try c.decodeIfPresent([String].self, forKey: .done) ?? []
    problems = try c.decodeIfPresent([String].self, forKey: .problems) ?? []
    unpacked = try c.decodeIfPresent([Int].self, forKey: .unpacked) ?? []
    work = try c.decodeIfPresent(String.self, forKey: .work)
    isHandedOver = try c.decodeIfPresent(Bool.self, forKey: .isHandedOver)
  }

  private enum CodingKeys: String, CodingKey { case steps, next, done, problems, unpacked, work, isHandedOver }

  /// Lists that grow with what the files were called stay small.
  mutating func note(done text: String) {
    if done.count < 50 { done.append(text) }
  }

  mutating func note(problem text: String) {
    if problems.count < 50 { problems.append(text) }
  }
}

/// What people can see of what happens after finishing.
public struct AfterwardsStatus: Sendable, Hashable {
  public enum Step: String, Sendable, Codable, CaseIterable {
    case rename, move, unpack, copyToCloud, notify, automation
  }

  /// What's under way or waits, nil once everything is done.
  public var step: Step?
  public var done: Int
  public var total: Int
  /// Of unpacking, from 0 to 1.
  public var progress: Double?
  /// It waits for something else, such as an upload to the cloud, or for the app to be open to run a Shortcut.
  public var isWaiting: Bool
  /// What went wrong, in words, such as an archive Swirl can't unpack.
  public var problems: [String]
  /// What was done, in words.
  public var results: [String]
}

/// Something only the app can do once a transfer is finished.
public enum AfterwardsAction: Sendable, Hashable {
  /// Copy its files to this folder in the cloud ("account/path").
  case copyToCloud(String)
  /// Tell the person what was done.
  case notify
  /// Run the Shortcut of this name on Apple's devices, or send the broadcast with it on Android.
  case automation(String)
}

/// Asks the app to do something once a transfer is finished. It answers with `TorrentSession.answerAfterwards`.
public struct AfterwardsRequest: Sendable, Hashable, Identifiable {
  public var id: TorrentID
  public var name: String
  /// The category's name.
  public var category: String?
  /// Which step this is, to answer with.
  public var step: Int
  public var action: AfterwardsAction
  /// Where the files are on this device, nil for a transfer that went to the cloud.
  public var content: URL?
  /// The app said earlier that it took this, for a copy that's under way.
  public var isHandedOver: Bool
  public var results: [String]
  public var problems: [String]
}

/// How the app did with an `AfterwardsRequest`.
public enum AfterwardsAnswer: Sendable, Hashable {
  /// It's under way, such as files that wait in the list of uploads. Ask again after the next start.
  case handedOver
  case done
  case failed(String)
}

/// What the engine says about categories, besides the snapshots.
public enum CategoryEvent: Sendable {
  /// How far changes to many transfers got.
  case batch(BatchStatus)
  case afterwards(AfterwardsRequest)
}

/// The session's own part for categories: events for the app, transfers that are busy, and how far unpacking got.
final class CategoryWork: Sendable {
  let events: AsyncStream<CategoryEvent>
  let continuation: AsyncStream<CategoryEvent>.Continuation

  struct State: Sendable {
    /// Transfers whose files something is working on now.
    var busy: Set<TorrentID> = []
    var progress: [TorrentID: Double] = [:]
    /// Moves of files that are under way, noted in the library.
    var relocations: [String: Relocation] = [:]
    var journal = BatchJournal()
    var isRunningBatches = false
    /// The session shuts down: batches stop after the transfer they're at, and what moved doesn't start again.
    var isStopping = false
    /// Batches whose remaining transfers are left as they are.
    var cancelled: Set<String> = []
    /// Steps the app was asked to do since the session started, as "ID#step", so that each is asked for once.
    var requested: Set<String> = []
    var lastProgressWake = ContinuousClock.now
  }

  let state = Mutex(State())

  init() {
    (events, continuation) = AsyncStream<CategoryEvent>.makeStream(bufferingPolicy: .bufferingNewest(200))
  }

  func isBusy(_ id: TorrentID) -> Bool { state.withLock { $0.busy.contains(id) } }

  /// False if it was busy already.
  func claim(_ id: TorrentID) -> Bool { state.withLock { $0.busy.insert(id).inserted } }

  func release(_ id: TorrentID) {
    state.withLock {
      $0.busy.remove(id)
      $0.progress[id] = nil
    }
  }
}
