import Foundation
import RemoteKit
import TorrentCore
import TorrentEngine

/// How a torrent is added on a server: where it goes there, and how it starts. The server's own settings and categories decide
/// what isn't chosen, as they do for what it adds itself.
public struct RemoteAddOptions: Sendable, Hashable {
  public enum Place: Sendable, Hashable {
    /// Where the server's settings and categories put new transfers.
    case usual
    /// A folder on the server, which has to be one it allows devices to name.
    case folder(String)
    /// A folder in one of the server's cloud accounts.
    case cloud(account: UUID, path: String)
  }

  public var place: Place = .usual
  public var category: CategoryChoice = .automatic
  public var startPaused = false
  public var sequential = false
  public var labels: [String] = []
  public var priority: TransferPriority = .normal
  /// By file index. Files that aren't named keep the usual priority.
  public var filePriorities: [Int: FilePriority] = [:]
  public var skipHashCheck = false

  public init() {}

  /// A torrent file larger than this doesn't fit into one message to a server (4 MB) once it's base64.
  public static let maximumTorrentFile = 3_000_000

  /// The arguments of `torrent.add` and `torrent.addMagnet` (`Engine.options` in the Android bridge).
  var arguments: [String: JSONValue] {
    var a: [String: JSONValue] = [
      "paused": .bool(startPaused), "sequential": .bool(sequential), "priority": .integer(Int64(priority.rawValue)), "skipHashCheck": .bool(skipHashCheck),
    ]
    if !labels.isEmpty { a["labels"] = .array(labels.map { .string($0) }) }
    if !filePriorities.isEmpty {
      a["filePriorities"] = .object(Dictionary(filePriorities.map { (String($0.key), JSONValue.integer(Int64($0.value.rawValue))) }, uniquingKeysWith: { first, _ in first }))
    }
    switch place {
    case .usual: break
    case .folder(let path):
      a["save"] = ["folder": .string(path)]
      a["placeIsChosen"] = true
    case .cloud(let account, let path):
      a["save"] = ["cloud": ["account": .string(account.uuidString), "path": .string(path)]]
      a["placeIsChosen"] = true
    }
    switch category {
    case .automatic: break
    case .noCategory: a["category"] = ""
    case .category(let id): a["category"] = .string(id)
    }
    return a
  }
}

/// What a server offers for new transfers: its usual place, and its categories.
public struct AddingChoices: Sendable, Hashable {
  public struct Category: Sendable, Hashable, Identifiable {
    public let id: String
    public let name: String
  }

  /// The server's download folder, a path there.
  public var folder: String?
  /// Its usual place in the cloud instead, if it has one: the account and the folder there.
  public var cloud: CloudPlace?
  public var categories: [Category]

  public struct CloudPlace: Sendable, Hashable {
    public let account: UUID
    public let path: String
  }

  public init(folder: String? = nil, cloud: CloudPlace? = nil, categories: [Category] = []) {
    self.folder = folder
    self.cloud = cloud
    self.categories = categories
  }

  /// From `settings.get` and, where the device may ask, `category.list`. What can't be read is left out.
  static func read(settings: JSONValue?, categories: JSONValue?) -> AddingChoices {
    var choices = AddingChoices()
    if let settings = try? Members(settings, at: "settings") {
      choices.folder = (try? settings.text("downloadFolderPath")) ?? nil
      if let cloud = (try? settings.object("downloadCloud")) ?? nil, let account = ((try? cloud.text("account")) ?? nil).flatMap(UUID.init(uuidString:)) {
        choices.cloud = CloudPlace(account: account, path: ((try? cloud.text("path")) ?? nil) ?? "")
      }
    }
    if let state = try? Members(categories, at: "categories"), let all = (try? state.object("settings")) ?? nil,
      let list = (try? all.list("categories", limit: 1_000)) ?? nil
    {
      choices.categories = list.compactMap { item in
        guard let category = try? Members(item, at: "categories"), let id = (try? category.text("id")) ?? nil, !id.isEmpty, id.utf8.count <= 128
        else { return nil }
        return Category(id: id, name: ((try? category.text("name")) ?? nil) ?? id)
      }
    }
    return choices
  }
}

extension PairedServer {
  /// Whether this device may call the method with these arguments there: it's one that devices may call at all
  /// (`RemoteMethods`), and its rights are enough.
  public func allows(_ method: String, _ arguments: JSONValue = [:]) -> Bool {
    guard let rule = RemoteMethods.all[method] else { return false }
    return rule.needs(arguments) <= device.rights
  }
}

extension RemoteError {
  /// The server has this transfer already. Like adding it on this device, that's no failure: it's there.
  public var isDuplicate: Bool {
    if case .failed(let failure) = self { return failure.code == "duplicate" }
    return false
  }
}
