import CloudStorage
import Foundation
import Observation
import RemoteKit
import RemoteModel
import TorrentCore
import TorrentEngine

/// What the sheet for adding on a paired server holds, on the Mac and on iPhone and iPad (ServerAddSheet): the torrent file or
/// magnet links, and where they go there. The server's own folder, categories and cloud connections are offered, since this
/// device's mean nothing there.
@Observable
@MainActor
final class ServerAddDraft {
  enum Place: Hashable {
    /// Where the server's settings and categories put it.
    case usual
    case category(String)
    /// A folder on the server that the person names. The server only takes those it allows.
    case folder
    /// A folder in one of the server's cloud connections, chosen by browsing it there.
    case cloud(CloudLocation)
  }

  let link: ServerLink
  /// A torrent file, or nil for magnet links.
  let pending: PendingTorrent?
  var magnets: String
  private(set) var choices = AddingChoices()
  private(set) var hasChoices = false
  /// The server's cloud connections, without those of services Swirl no longer works with.
  private(set) var accounts: [CloudAccount] = []
  var place = Place.usual
  var folder = ""
  var startPaused = false
  var sequential = false
  var priority = TransferPriority.normal
  /// Files of a torrent file that aren't downloaded.
  var skipped: Set<Int> = []
  private(set) var isAdding = false
  /// Why the last try didn't work, in the sheet itself, where it can be put right.
  private(set) var problem: String?
  /// What a torrent file's pieces need on the server on their way to the folder chosen in its cloud, for the files that are
  /// chosen, as the server says (`torrent.space`). Nil when they fit in its memory, or nothing there is chosen.
  private(set) var space: TemporarySpace?
  /// The server's name for the torrent file it looked at for that.
  @ObservationIgnored private var token: String?

  init(link: ServerLink, pending: PendingTorrent?, magnets: String = "") {
    self.link = link
    self.pending = pending
    self.magnets = magnets
  }

  var files: [TorrentFile] { pending?.metainfo.info.contentFiles ?? [] }

  var links: [String] {
    magnets.split(whereSeparator: \.isNewline).map { $0.trimmingCharacters(in: .whitespaces) }.filter { $0.lowercased().hasPrefix("magnet:?") }
  }

  var canAdd: Bool {
    guard !isAdding, link.allows("torrent.addMagnet") else { return false }
    if place == .folder, !folder.trimmingCharacters(in: .whitespaces).hasPrefix("/") { return false }
    if case .cloud(let chosen) = place, !accounts.contains(where: { $0.id == chosen.account }) { return false }
    // Its pieces can't wait on the server without room for them.
    if case .cloud = place, space?.isEnough == false { return false }
    return pending.map { _ in skipped.count < files.count } ?? !links.isEmpty
  }

  /// The server's folder, categories and cloud connections, once.
  func load() async {
    guard !hasChoices else { return }
    if let choices = try? await link.addingChoices() {
      self.choices = choices
      if folder.isEmpty { folder = choices.folder ?? "" }
    }
    // Asked of the server itself, which may not be the one that's shown.
    if link.allows("cloud.accounts"), let answer = try? await link.call("cloud.accounts"), let cloud = try? RemoteStates.cloud(["accounts": answer]) {
      accounts = cloud.accounts.compactMap(ServerMirror.account).filter { $0.retired == nil }
    }
    hasChoices = true
  }

  /// What the space depends on, for the sheets to ask again when it changes.
  struct SpaceQuestion: Hashable {
    let place: Place
    let skipped: Set<Int>
  }

  var spaceQuestion: SpaceQuestion { SpaceQuestion(place: place, skipped: skipped) }

  /// Asks the server what a torrent file's pieces need there on their way to the folder chosen in its cloud, for the files that
  /// are chosen, as Android's sheet does. The file is looked at there once; a server without `torrent.space` says it for all files.
  func measureSpace() async {
    guard let pending, case .cloud = place, pending.data.count <= RemoteAddOptions.maximumTorrentFile, link.allows("torrent.space") else {
      space = nil
      return
    }
    do {
      if token == nil {
        let inspected = try await link.call("torrent.inspect", ["base64": JSONValue(bytes: pending.data)])
        guard !Task.isCancelled, let given = inspected["token"]?.stringValue, !given.isEmpty, given.utf8.count <= 128 else { return }
        token = given
        space = Self.temporarySpace(in: inspected["temporarySpace"])
      }
      guard let token else { return }
      let arguments: JSONValue = ["token": .string(token), "skipped": .array(skipped.sorted().map { JSONValue.integer(Int64($0)) })]
      let chosen = Self.temporarySpace(in: try await link.call("torrent.space", arguments)["temporarySpace"])
      guard !Task.isCancelled else { return }
      space = chosen
    } catch RemoteError.unknownMethod(_) {
      // An older server: what it said when it looked at the torrent stays, which is for all of its files.
    } catch {
      // The server forgot the torrent it looked at, or can't be reached: it's looked at again the next time.
      token = nil
    }
  }

  /// {needed, available?} of the server's answer, in bytes, or nil when its pieces fit in memory there or it isn't one.
  static func temporarySpace(in value: JSONValue?) -> TemporarySpace? {
    guard case .integer(let needed)? = value?["needed"], needed > 0 else { return nil }
    guard case .integer(let available)? = value?["available"], available >= 0 else { return TemporarySpace(needed: needed, available: nil) }
    return TemporarySpace(needed: needed, available: available)
  }

  /// What the space says, in this device's words, which name the server, since the pieces wait there and not here.
  var spaceNote: String? {
    guard let space else { return nil }
    let size = ByteCountFormatter.string(fromByteCount: space.needed, countStyle: .file)
    return String(localized: "This torrent has very large pieces. “\(link.name)” needs up to \(size) of temporary space for them.")
  }

  var spaceProblem: String? {
    guard let space, !space.isEnough else { return nil }
    let size = ByteCountFormatter.string(fromByteCount: space.missing, countStyle: .file)
    return String(localized: "There isn’t enough free space on “\(link.name)”: \(size) more is needed.")
  }

  /// - Returns: Whether everything is on the server now, which it also is when it was there before.
  func add(_ store: TorrentStore) async -> Bool {
    isAdding = true
    problem = nil
    defer { isAdding = false }
    var options = RemoteAddOptions()
    place.apply(to: &options, folder: folder)
    options.startPaused = startPaused
    options.sequential = sequential
    options.priority = priority
    options.filePriorities = Dictionary(skipped.map { ($0, FilePriority.skip) }, uniquingKeysWith: { first, _ in first })
    let magnets = links
    let count = pending == nil ? magnets.count : 1
    for index in 0..<count {
      do {
        let id: TorrentID
        if let pending {
          id = try await link.add(torrentFile: pending.data, options: options)
        } else {
          id = try await link.add(magnet: magnets[index], options: options)
        }
        store.selection = [id]
      } catch let error as RemoteError where error.isDuplicate {
        continue
      } catch {
        problem = error.localizedDescription
        return false
      }
    }
    return true
  }

  // MARK: The server's cloud

  /// Whether a folder in the server's cloud can be chosen: browsing it there needs `control`. Adding there only needs `add`.
  var canChooseCloud: Bool { link.allows("cloud.list") }

  /// Why the server's cloud isn't offered, while it has connections this device can't browse.
  var cloudNote: String? { canChooseCloud || accounts.isEmpty ? nil : CloudStore.browsingNote }

  /// The choice that stands for a connection: the folder chosen in it, or its top folder.
  func cloudPlace(in account: UUID) -> Place {
    if case .cloud(let chosen) = place, chosen.account == account { return place }
    return .cloud(CloudLocation(account: account, path: ""))
  }

  /// The connection to browse, through the server, which may not be the one that's shown.
  func drive(for account: UUID) -> ServerDrive { ServerDrive(link: link, account: account) }

  /// "Backblaze B2 › Films", as the server's connections are named.
  func title(of place: CloudLocation) -> String {
    let name = accounts.first { $0.id == place.account }?.name ?? String(localized: "Removed Connection")
    return place.path.isEmpty ? name : "\(name) › \(place.path.replacingOccurrences(of: "/", with: " › "))"
  }

  /// Where the server puts new transfers when nothing is chosen: its folder, or a folder in its cloud.
  var usualPlace: String? {
    if let cloud = choices.cloud, accounts.contains(where: { $0.id == cloud.account }) { return title(of: CloudLocation(account: cloud.account, path: cloud.path)) }
    return choices.folder
  }
}

extension ServerAddDraft.Place {
  /// Where and in which category the server puts the transfers, as `RemoteAddOptions` say it to the bridge.
  /// - Parameter folder: The one typed for `.folder`.
  func apply(to options: inout RemoteAddOptions, folder: String) {
    switch self {
    case .usual: break
    case .category(let id): options.category = .category(id)
    case .folder: options.place = .folder(folder.trimmingCharacters(in: .whitespacesAndNewlines))
    case .cloud(let place): options.place = .cloud(account: place.account, path: place.path)
    }
  }

  /// The folder of the connection that's chosen, or "" for its top folder.
  var cloudPath: String {
    if case .cloud(let place) = self { return place.path }
    return ""
  }
}

extension ServerLink {
  /// How it is, in a few words, for the switch and VoiceOver.
  var stateText: String {
    switch status {
    case .connected: isCurrent || !isShown ? String(localized: "Connected") : String(localized: "Connecting…")
    case .connecting: String(localized: "Connecting…")
    case .waiting, .stopped: String(localized: "Can’t be reached")
    case .ended(let error):
      switch error {
      case .removed: String(localized: "This device was removed")
      case .wrongServer: String(localized: "Its key changed")
      case .version: String(localized: "Needs another version")
      default: String(localized: "Can’t be reached")
      }
    }
  }

  /// What this device may do there.
  var rightsText: String {
    switch rights {
    case .look: String(localized: "Can see transfers")
    case .add: String(localized: "Can see and add transfers")
    case .control: String(localized: "Can control transfers")
    case .manage: String(localized: "Can manage everything")
    }
  }

  /// Whether what's shown may be old: then the screens say how old.
  var isOld: Bool { !isCurrent }

  /// "Shown as it was 5 minutes ago", or nil while it's current or nothing is known yet.
  var ageText: String? {
    guard isOld, let asOf else { return nil }
    let age = asOf.formatted(.relative(presentation: .named))
    return String(localized: "Shown as it was \(age).")
  }

  /// What the line over its transfers says while they may be old, or it can't be used any more.
  var bannerTitle: String {
    if endedError != nil { return stateText }
    switch status {
    case .connected, .connecting: return String(localized: "Connecting to “\(name)”…")
    default: return String(localized: "Can’t Reach “\(name)”")
    }
  }

  /// What can be done about it, in a sentence, when it's more than waiting for the network.
  var advice: String? { endedError?.localizedDescription }
}
