import AppIntents
import Foundation
import TorrentEngine

/// A transfer, as Shortcuts and Siri see it: this device's, or a paired server's as the app last knew it.
struct TransferEntity: AppEntity {
  static let typeDisplayRepresentation: TypeDisplayRepresentation = "Transfer"
  static let defaultQuery = TransferQuery()

  /// This device's transfers have their own ID, which is what Shortcuts set up before kept. A server's is "server's ID:transfer's ID".
  var id: String
  var name: String
  var progress: Double
  var isPaused: Bool
  /// The server's name, for a server's transfer.
  var server: String?

  var displayRepresentation: DisplayRepresentation {
    let detail = [server, Format.percent(progress), isPaused ? String(localized: "Paused") : nil].compactMap(\.self).joined(separator: " · ")
    return DisplayRepresentation(title: "\(name)", subtitle: "\(detail)", image: .init(systemName: isPaused ? "pause.circle" : "arrow.down.circle"))
  }

  init(_ transfer: SharedTransferState.Transfer, on server: SharedServers.Server? = nil) {
    id = server.map { "\($0.id):\(transfer.id)" } ?? transfer.id
    name = transfer.name
    progress = transfer.progress
    isPaused = transfer.isPaused
    self.server = server?.name
  }

  /// The server it's on, by its ID, and its own ID there. A server's ID has no colon in it, nor does a transfer's.
  var place: (server: String?, transfer: String) {
    let parts = id.split(separator: ":", maxSplits: 1).map(String.init)
    guard parts.count == 2, SharedServers.isServerID(parts[0]) else { return (nil, id) }
    return (parts[0], parts[1])
  }

  /// Where a command about it goes.
  var source: TransferSourceEntity {
    place.server.map { TransferSourceEntity(id: $0, name: server ?? "") } ?? TransferSourceEntity(id: "device", name: String(localized: "This Device"))
  }
}

struct TransferQuery: EntityStringQuery {
  private var all: [TransferEntity] {
    var seen = Set<String>()
    var all: [TransferEntity] = []
    if let state = SharedTransferState.read() {
      all += (state.transfers + state.recentlyCompleted).filter { seen.insert($0.id).inserted }.map { TransferEntity($0) }
    }
    // Each server's as the app last knew them: only the one that's shown is current.
    for server in SharedServers.read()?.servers ?? [] {
      guard let state = SharedTransferState.read(server: server.id) else { continue }
      all += (state.transfers + state.recentlyCompleted).filter { seen.insert("\(server.id):\($0.id)").inserted }.map { TransferEntity($0, on: server) }
    }
    return all
  }

  func entities(for identifiers: [String]) async throws -> [TransferEntity] {
    all.filter { identifiers.contains($0.id) }
  }

  func entities(matching string: String) async throws -> [TransferEntity] {
    all.filter { $0.name.localizedStandardContains(string) }
  }

  func suggestedEntities() async throws -> [TransferEntity] { all }
}

struct PauseTransferShortcut: AppIntent {
  static let title: LocalizedStringResource = "Pause a Transfer"
  static let description = IntentDescription("Pauses one transfer.")

  @Parameter(title: "Transfer")
  var transfer: TransferEntity

  func perform() async throws -> some IntentResult & ProvidesDialog {
    let id = transfer.place.transfer
    if let server = try await ServerRoute.send(.pause(id), for: transfer.source, needs: .control) {
      SharedTransferState.modify(server: server.id) { $0.pause(id) }
      return .result(dialog: "Paused \(transfer.name) on “\(server.name)”.")
    }
    SharedCommands.send(.pause(id))
    return .result(dialog: "Paused \(transfer.name).")
  }
}

struct ResumeTransferShortcut: AppIntent {
  static let title: LocalizedStringResource = "Resume a Transfer"
  static let description = IntentDescription("Resumes one transfer.")

  @Parameter(title: "Transfer")
  var transfer: TransferEntity

  func perform() async throws -> some IntentResult & ProvidesDialog {
    let id = transfer.place.transfer
    if let server = try await ServerRoute.send(.resume(id), for: transfer.source, needs: .control) {
      SharedTransferState.modify(server: server.id) { $0.resume(id) }
      return .result(dialog: "Resumed \(transfer.name) on “\(server.name)”.")
    }
    SharedCommands.send(.resume(id))
    return .result(dialog: "Resumed \(transfer.name).")
  }
}

struct ToggleAlternativeSpeedsIntent: AppIntent {
  static let title: LocalizedStringResource = "Toggle Alternative Speed Limits"
  static let description = IntentDescription("Switches Swirl between normal and alternative speed limits.")

  /// This device, a paired server, or nothing for what Swirl shows (ServerIntents.swift).
  @Parameter(title: "Swirl")
  var source: TransferSourceEntity?

  func perform() async throws -> some IntentResult & ProvidesDialog {
    let enabled = !(SharedTransferState.read(ServerRoute.place(of: source))?.alternativeSpeeds ?? false)
    // A server's speed limits are its settings, which only a device that manages it may change.
    if let server = try await ServerRoute.send(.setAlternativeSpeeds(enabled), for: source, needs: .manage) {
      SharedTransferState.modify(server: server.id) { $0.alternativeSpeeds = enabled }
      return .result(dialog: enabled ? "Alternative speed limits are on for “\(server.name)”." : "Alternative speed limits are off for “\(server.name)”.")
    }
    SharedCommands.send(.setAlternativeSpeeds(enabled))
    return .result(dialog: enabled ? "Alternative speed limits are on." : "Alternative speed limits are off.")
  }
}

struct AddMagnetLinkIntent: AppIntent {
  static let title: LocalizedStringResource = "Add Magnet Link"
  static let description = IntentDescription("Starts downloading a magnet link in Swirl.")

  @Parameter(title: "Magnet Link", requestValueDialog: "Which magnet link should Swirl download?")
  var link: String

  /// Where it's downloaded: this device, a paired server, or nothing for what Swirl shows. A server keeps it in its own folders.
  @Parameter(title: "Swirl")
  var source: TransferSourceEntity?

  func perform() async throws -> some IntentResult & ProvidesDialog {
    guard let magnet = try? MagnetLink(link) else {
      return .result(dialog: "That isn’t a valid magnet link.")
    }
    if let server = try await ServerRoute.send(.addMagnet(magnet.uri), for: source, needs: .add) {
      guard let name = magnet.displayName else { return .result(dialog: "Added the magnet link to “\(server.name)”.") }
      return .result(dialog: "Added \(name) to “\(server.name)”.")
    }
    SharedCommands.send(.addMagnet(magnet.uri))
    guard let name = magnet.displayName else { return .result(dialog: "Added the magnet link to Swirl.") }
    return .result(dialog: "Added \(name) to Swirl.")
  }
}

struct TransferStatusIntent: AppIntent {
  static let title: LocalizedStringResource = "Get Transfer Status"
  static let description = IntentDescription("Tells you what Swirl is downloading and how fast.")

  @Parameter(title: "Swirl")
  var source: TransferSourceEntity?

  func perform() async throws -> some IntentResult & ProvidesDialog & ReturnsValue<String> {
    switch ServerRoute.place(of: source) {
    case .gone: throw ServerOrderError.gone
    case .device:
      guard let state = SharedTransferState.read(), state.appIsRunning else {
        return .result(value: String(localized: "Not running"), dialog: "Swirl isn’t running.")
      }
      let summary = Self.summary(of: state)
      return .result(value: summary, dialog: "\(summary)")
    case .server(let server):
      // What the app last knew: only the server that's shown is watched, and only while Swirl runs.
      guard let state = SharedTransferState.read(server: server.id) else {
        return .result(value: String(localized: "Not known yet"), dialog: "Swirl doesn’t know yet what “\(server.name)” is doing. Show it in Swirl once.")
      }
      var summary = Self.summary(of: state)
      if !state.appIsRunning { summary = String(localized: "As of \(Self.time(state.asOf ?? state.updated)): \(summary)") }
      let text = String(localized: "“\(server.name)”: \(summary)")
      return .result(value: text, dialog: "\(text)")
    }
  }

  /// Speeds only while they're current: what's old says how many, not how fast.
  private static func summary(of state: SharedTransferState) -> String {
    if state.downloadingCount == 0 { return String(localized: "Nothing is downloading. \(state.seedingCount) transfers are seeding.") }
    guard state.appIsRunning else { return String(localized: "\(state.downloadingCount) downloading, \(state.seedingCount) seeding.") }
    let down = Format.rate(state.downloadRate, idle: Format.zeroRate)
    let up = Format.rate(state.uploadRate, idle: Format.zeroRate)
    return String(localized: "\(state.downloadingCount) downloading at \(down), uploading at \(up).")
  }

  /// The time alone for today, and the day too for anything older, as widgets say it (`PlaceLine`, a view, which this can't call).
  private static func time(_ date: Date) -> String {
    Calendar.current.isDateInToday(date) ? date.formatted(date: .omitted, time: .shortened) : date.formatted(.dateTime.day().month(.abbreviated).hour().minute())
  }
}

struct SwirlShortcuts: AppShortcutsProvider {
  static var appShortcuts: [AppShortcut] {
    AppShortcut(
      intent: TransferStatusIntent(),
      phrases: ["What’s downloading in \(.applicationName)", "Get \(.applicationName) status"],
      shortTitle: "Transfer Status", systemImageName: "arrow.down.circle")
    AppShortcut(
      intent: PauseAllTransfersIntent(),
      phrases: ["Pause all transfers in \(.applicationName)", "Pause \(.applicationName)"],
      shortTitle: "Pause All", systemImageName: "pause.fill")
    AppShortcut(
      intent: ResumeAllTransfersIntent(),
      phrases: ["Resume all transfers in \(.applicationName)", "Resume \(.applicationName)"],
      shortTitle: "Resume All", systemImageName: "play.fill")
    AppShortcut(
      intent: ToggleAlternativeSpeedsIntent(),
      phrases: ["Toggle alternative speed limits in \(.applicationName)", "Slow down \(.applicationName)"],
      shortTitle: "Alternative Speeds", systemImageName: "tortoise")
    AppShortcut(
      intent: AddMagnetLinkIntent(),
      phrases: ["Add a magnet link to \(.applicationName)"],
      shortTitle: "Add Magnet Link", systemImageName: "link.badge.plus")
  }
}
