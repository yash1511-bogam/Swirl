import Foundation

/// A service that earlier versions saved files to and this one doesn't work with: Box, OneDrive, Google Drive and Dropbox.
/// They only let apps in that are registered with them, which Swirl gave up. A connection that was saved for one still opens
/// with all the others, so that nothing else is lost: it's shown as no longer supported, nothing is ever sent to the service,
/// and what it saved, its keys and its sign-in, stays in the encrypted file as it was until the person removes it.
public struct RetiredService: Sendable, Hashable {
  /// The name it was saved with, such as "box".
  public let kind: String
  /// What an earlier version kept of a person's sign-in, which nothing reads anymore.
  let signIn: SavedValue?

  /// The names earlier versions saved connections with.
  static let kinds: Set<String> = ["box", "oneDrive", "googleDrive", "dropbox"]

  init(kind: String, signIn: SavedValue?) {
    self.kind = kind
    self.signIn = signIn
  }

  /// The service's own name, which isn't translated.
  public var name: String {
    switch kind {
    case "box": "Box"
    case "oneDrive": "OneDrive"
    case "googleDrive": "Google Drive"
    default: "Dropbox"
    }
  }

  /// What's said wherever the connection is shown or used.
  public var problem: String { CloudError.retired(name).localizedDescription }
}

/// A retired connection's drive (`RetiredService`). It never contacts anyone: everything it's asked says that Swirl no longer
/// works with the service, which waiting doesn't change, so transfers that go there stop and say so.
struct RetiredDrive: CloudDrive {
  let name: String

  private var refusal: CloudError { .retired(name) }

  func list(_ folder: String) async throws -> [CloudItem] { throw refusal }
  func createFolder(_ path: String) async throws { throw refusal }
  func delete(_ item: CloudItem) async throws { throw refusal }
  func write(to path: String, size: Int64?, resuming checkpoint: CloudCheckpoint?, progress: @escaping @Sendable (Int64) -> Void) async throws
    -> any CloudWriter
  {
    throw refusal
  }
  func read(_ item: CloudItem, range: Range<Int64>) async throws -> Data { throw refusal }
  func readVersioned(_ item: CloudItem, range: Range<Int64>) async throws -> CloudBytes { throw refusal }
  func rename(_ item: CloudItem, to name: String) async throws -> CloudItem { throw refusal }
  func move(_ item: CloudItem, to folder: String) async throws -> CloudItem { throw refusal }
  func copy(_ item: CloudItem, to folder: String) async throws -> CloudItem { throw refusal }
  func space() async throws -> CloudSpace { throw refusal }
  func shareLink(for item: CloudItem) async throws -> URL { throw refusal }
  func shareLink(for item: CloudItem, lasting lifetime: CloudLinkLifetime) async throws -> URL { throw refusal }
  func search(_ text: String, in folder: String) async throws -> [CloudItem] { throw refusal }
  var capabilities: CloudCapabilities { [] }
  var linkLifetimes: [CloudLinkLifetime] { [] }
}

extension CloudDrive {
  /// What's said instead of using it, for a connection to a service Swirl no longer works with (`RetiredService`). Nil for
  /// every other one.
  public var retirement: String? { (self as? RetiredDrive).map { CloudError.retired($0.name).localizedDescription } }
}

/// Something a decoder had, kept as it was so that it's written again the same way, without knowing what it means.
indirect enum SavedValue: Codable, Sendable, Hashable {
  case null
  case flag(Bool)
  case number(Double)
  case text(String)
  case list([SavedValue])
  case object([String: SavedValue])

  /// Deeper than this, what's there is dropped instead of read. What earlier versions saved is only a few levels deep.
  private static let deepest = 32

  init(from decoder: any Decoder) throws {
    guard decoder.codingPath.count <= Self.deepest else {
      self = .null
      return
    }
    if let object = try? decoder.container(keyedBy: Name.self) {
      var members: [String: SavedValue] = [:]
      for key in object.allKeys { members[key.stringValue] = try object.decode(SavedValue.self, forKey: key) }
      self = .object(members)
    } else if var list = try? decoder.unkeyedContainer() {
      var items: [SavedValue] = []
      while !list.isAtEnd { items.append(try list.decode(SavedValue.self)) }
      self = .list(items)
    } else {
      let value = try decoder.singleValueContainer()
      if value.decodeNil() {
        self = .null
      } else if let flag = try? value.decode(Bool.self) {
        self = .flag(flag)
      } else if let number = try? value.decode(Double.self) {
        self = .number(number)
      } else {
        self = .text(try value.decode(String.self))
      }
    }
  }

  func encode(to encoder: any Encoder) throws {
    switch self {
    case .object(let members):
      var object = encoder.container(keyedBy: Name.self)
      for (key, value) in members { try object.encode(value, forKey: Name(key)) }
    case .list(let items):
      var list = encoder.unkeyedContainer()
      for item in items { try list.encode(item) }
    case .null:
      var value = encoder.singleValueContainer()
      try value.encodeNil()
    case .flag(let flag):
      var value = encoder.singleValueContainer()
      try value.encode(flag)
    case .number(let number):
      var value = encoder.singleValueContainer()
      try value.encode(number)
    case .text(let text):
      var value = encoder.singleValueContainer()
      try value.encode(text)
    }
  }

  /// Any name in an object.
  private struct Name: CodingKey {
    let stringValue: String
    var intValue: Int? { nil }

    init(_ text: String) { stringValue = text }
    init?(stringValue: String) { self.stringValue = stringValue }
    init?(intValue: Int) { return nil }
  }
}
