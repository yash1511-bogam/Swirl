import Foundation

/// JSON Merge Patch (RFC 7396): how a state changes from one update to the next. Members that are in the patch replace those of
/// the state, objects are patched member by member, and a null removes a member.
public enum MergePatch {
  public static func apply(_ patch: JSONValue, to target: JSONValue) -> JSONValue {
    guard case .object(let changes) = patch else { return patch }
    var members = target.objectValue ?? [:]
    for (name, change) in changes {
      if change == .null {
        members[name] = nil
      } else {
        members[name] = apply(change, to: members[name] ?? .null)
      }
    }
    return .object(members)
  }

  /// The patch that turns `old` into `new`, or nil when nothing changed.
  ///
  /// A patch has no way to set a member to null, so both are expected without nulls in their objects (`withoutNulls`).
  public static func diff(from old: JSONValue, to new: JSONValue) -> JSONValue? {
    guard old != new else { return nil }
    guard case .object(let before) = old, case .object(let after) = new else { return new }
    var patch: [String: JSONValue] = [:]
    for name in before.keys where after[name] == nil { patch[name] = .null }
    for (name, value) in after {
      if let previous = before[name] {
        if let change = diff(from: previous, to: value) { patch[name] = change }
      } else {
        patch[name] = value
      }
    }
    return patch.isEmpty ? nil : .object(patch)
  }
}

/// How a topic's state is written while it travels. Lists of things with an id become objects by that id, so that a patch only
/// carries the things that changed, and not all thousand torrents again: `[{id: a, …}, {id: b, …}]` is sent as
/// `{"@items": {a: {…}, b: {…}}, "@order": [a, b]}`.
public struct TopicShape: Sendable, Hashable {
  public struct Keyed: Sendable, Hashable {
    /// The names on the way to the list; "*" stands for every member of an object.
    public let path: [String]
    /// The member of each item that tells them apart.
    public let key: String

    public init(_ path: [String], by key: String) {
      self.path = path
      self.key = key
    }
  }

  public let keyed: [Keyed]

  public init(_ keyed: [Keyed] = []) { self.keyed = keyed }

  static let items = "@items", order = "@order"

  /// The form that travels.
  public func flatten(_ value: JSONValue) -> JSONValue {
    keyed.reduce(value) { value, keyed in Self.transform(value, keyed.path[...], toKeyed: true, by: keyed.key) }
  }

  /// The form the bridge's events have.
  public func unflatten(_ value: JSONValue) -> JSONValue {
    keyed.reversed().reduce(value) { value, keyed in Self.transform(value, keyed.path[...], toKeyed: false, by: keyed.key) }
  }

  private static func transform(_ value: JSONValue, _ path: ArraySlice<String>, toKeyed: Bool, by key: String) -> JSONValue {
    guard let first = path.first else { return toKeyed ? keyedForm(value, by: key) : listForm(value) }
    guard case .object(var members) = value else { return value }
    if first == "*" {
      for (name, member) in members { members[name] = transform(member, path.dropFirst(), toKeyed: toKeyed, by: key) }
    } else if let member = members[first] {
      members[first] = transform(member, path.dropFirst(), toKeyed: toKeyed, by: key)
    }
    return .object(members)
  }

  private static func keyedForm(_ value: JSONValue, by key: String) -> JSONValue {
    guard case .array(let list) = value else { return value }
    var byID: [String: JSONValue] = [:]
    var order: [JSONValue] = []
    order.reserveCapacity(list.count)
    for item in list {
      // Without an id of its own for each, the list stays as it is.
      guard let identifier = Self.id(of: item, key), byID[identifier] == nil else { return value }
      byID[identifier] = item
      order.append(.string(identifier))
    }
    return .object([items: .object(byID), self.order: .array(order)])
  }

  private static func listForm(_ value: JSONValue) -> JSONValue {
    guard case .object(let members) = value, members.count == 2, case .object(let byID)? = members[items], case .array(let ids)? = members[order]
    else { return value }
    return .array(ids.compactMap { $0.stringValue.flatMap { byID[$0] } })
  }

  private static func id(of item: JSONValue, _ key: String) -> String? {
    switch item[key] {
    case .string(let text)?: text
    case .integer(let number)?: String(number)
    default: nil
    }
  }
}

/// The states and events that devices can watch. They're the Android bridge's events (Docs/MOBILE.md), with the same names
/// and contents.
public enum RemoteTopics {
  /// Topics whose latest value is all that counts: a device gets it whole, and then only what changed.
  public static let states: [String: TopicShape] = [
    "update": TopicShape([.init(["torrents"], by: "id"), .init(["labels"], by: "name"), .init(["trackers"], by: "host")]),
    "media": TopicShape([.init(["items"], by: "id")]),
    "uploads": TopicShape([.init(["items"], by: "id")]),
    "feeds": TopicShape([.init(["feeds"], by: "id"), .init(["items", "*"], by: "id")]),
    "feedRules": TopicShape([.init(["rules"], by: "id"), .init(["history"], by: "id"), .init(["waiting"], by: "id")]),
    "cloud": TopicShape([.init(["accounts"], by: "id")]),
    "settings": TopicShape(),
    // Categories with their rules, how many transfers each has, and changes of many transfers at once.
    "categories": TopicShape([.init(["settings", "categories"], by: "id"), .init(["settings", "rules"], by: "id"), .init(["batches"], by: "id")]),
    // Uploads that services keep unfinished, by connection, and folders kept in step with the cloud.
    "unfinished": TopicShape([.init(["accounts", "*", "uploads"], by: "id")]),
    "sync": TopicShape([.init(["pairs"], by: "id")]),
    // Web downloads, in the queue's order.
    "web": TopicShape([.init(["downloads"], by: "id")]),
    // The server's own pages: the route with the Test, its backups with what's under way, and what each watched folder did.
    // They're small, so their lists travel whole.
    "route": TopicShape(),
    "backups": TopicShape(),
    "watchedFolders": TopicShape(),
  ]

  /// Topics that happen once, such as a transfer that finished. A device that isn't connected then doesn't get them later.
  /// `uploadsFinished` says that nothing is left to send to the cloud, for the notification at the end, as on the server itself.
  /// `reveal` isn't among them: it opens a folder on the device itself. Nor are `webNotify` and `webAutomation`, which are what a
  /// category does on the server itself once a web download is done.
  public static let events: Set<String> = [
    "completed", "failed", "metadata", "mediaCompleted", "mediaFailed", "webCompleted", "webFailed", "uploadsFinished", "problem", "creating",
  ]

  public static var all: Set<String> { Set(states.keys).union(events) }
}
