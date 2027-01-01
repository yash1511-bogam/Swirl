import Foundation
import TorrentEngine

// What Kotlin sends with a call, read by itself: the engine's tests and attack tests link this file as it is (the
// `bridge-arguments` entrance), with App/Model/SaveLocation.swift, so it needs nothing else of the bridge.

enum BridgeError: Error, LocalizedError {
  case missing(String)
  case unknownMethod(String)
  case notRunning

  var errorDescription: String? {
    switch self {
    case .missing(let what): "Missing or wrong value: \(what)"
    case .unknownMethod(let name): "Unknown method: \(name)"
    case .notRunning: "The engine isn’t running."
    }
  }
}

/// What a call was given.
struct Arguments {
  let values: [String: Any]

  init(_ data: Data) { values = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] ?? [:] }

  func number(_ key: String) -> NSNumber? { values[key] as? NSNumber ?? (values[key] as? String).flatMap(Double.init).map { NSNumber(value: $0) } }
  func optionalText(_ key: String) -> String? { values[key] as? String }
  func text(_ key: String) throws -> String {
    guard let value = optionalText(key) else { throw BridgeError.missing(key) }
    return value
  }
  func integer(_ key: String) -> Int? { number(key)?.intValue }
  func flag(_ key: String, _ usual: Bool = false) -> Bool { number(key)?.boolValue ?? usual }
  func list(_ key: String) -> [Any] { values[key] as? [Any] ?? [] }
  func texts(_ key: String) -> [String] { list(key).compactMap { $0 as? String } }

  func torrents() throws -> [TorrentID] {
    let ids = values["ids"] == nil ? [try text("id")] : texts("ids")
    return ids.map(TorrentID.init(rawValue:))
  }
  func torrent() throws -> TorrentID { TorrentID(rawValue: try text("id")) }
  func uuid(_ key: String = "id") throws -> UUID {
    guard let id = UUID(uuidString: try text(key)) else { throw BridgeError.missing(key) }
    return id
  }
  /// {"folder":…} or {"cloud":{"account":…,"path":…}}, or nil for the usual place.
  func place(_ key: String = "save") throws -> SaveLocation? {
    guard let value = values[key] as? [String: Any] else { return nil }
    // An empty one would be the system's own folder, where nothing can be saved.
    if let folder = value["folder"] as? String { return folder.isEmpty ? nil : .folder(URL(filePath: folder, directoryHint: .isDirectory)) }
    guard let cloud = value["cloud"] as? [String: Any], let id = (cloud["account"] as? String).flatMap(UUID.init(uuidString:)) else { return nil }
    return .cloud(CloudLocation(account: id, path: cloud["path"] as? String ?? ""))
  }
  func priorities(_ key: String) -> [Int: FilePriority] {
    var result: [Int: FilePriority] = [:]
    for (index, value) in values[key] as? [String: Any] ?? [:] {
      if let index = Int(index), let priority = (value as? NSNumber).flatMap({ FilePriority(rawValue: $0.intValue) }) { result[index] = priority }
    }
    return result
  }
}
