import CloudStorage
import Foundation
import MediaKit
import SwirlJNI
import TorrentEngine

/// Turns the engine's values into JSON. Docs/MOBILE.md lists the shapes.
enum JSON {
  typealias Object = [String: Any]

  static func data(_ value: Any) -> Data {
    (try? JSONSerialization.data(withJSONObject: value, options: [.fragmentsAllowed, .withoutEscapingSlashes])) ?? Data("null".utf8)
  }

  /// Leaves out what's nil, and numbers JSON has no words for.
  static func object(_ values: KeyValuePairs<String, Any?>) -> Object {
    var result: Object = [:]
    for (key, value) in values {
      guard let value else { continue }
      if let number = value as? Double, !number.isFinite { continue }
      result[key] = value
    }
    return result
  }

  static func encode(_ value: some Encodable) -> Any {
    let encoder = JSONEncoder()
    encoder.dateEncodingStrategy = .secondsSince1970
    guard let data = try? encoder.encode(value) else { return NSNull() }
    return (try? JSONSerialization.jsonObject(with: data, options: .fragmentsAllowed)) ?? NSNull()
  }

  static func decode<T: Decodable>(_ type: T.Type, _ value: Any?) throws -> T {
    guard let value else { throw BridgeError.missing(String(describing: type)) }
    let decoder = JSONDecoder()
    decoder.dateDecodingStrategy = .secondsSince1970
    return try decoder.decode(type, from: data(value))
  }

  static func torrent(_ t: TorrentSnapshot) -> Object {
    object([
      "id": t.id.rawValue, "name": t.name, "activity": t.activity.rawValue, "hasMetadata": t.hasMetadata, "progress": t.progress,
      "checkProgress": t.checkProgress, "wantedSize": t.wantedSize, "totalSize": t.totalSize, "completedSize": t.completedSize,
      "downloadRate": t.downloadRate, "uploadRate": t.uploadRate, "eta": t.eta, "connectedSeeds": t.connectedSeeds,
      "connectedPeers": t.connectedPeers, "swarmSeeds": t.swarmSeeds, "swarmLeechers": t.swarmLeechers, "uploadedTotal": t.uploadedTotal,
      "downloadedTotal": t.downloadedTotal, "ratio": t.ratio, "addedDate": t.addedDate.timeIntervalSince1970,
      "completedDate": t.completedDate?.timeIntervalSince1970, "savePath": t.savePath, "errorMessage": t.errorMessage, "isPrivate": t.isPrivate,
      "labels": t.labels, "trackerHosts": t.trackerHosts, "isSequential": t.isSequential, "isForceStarted": t.isForceStarted,
      "queuePosition": t.queuePosition, "availability": t.availability, "infoHashV1": t.infoHashV1, "infoHashV2": t.infoHashV2,
      "version": t.version?.rawValue, "downloadLimit": t.downloadLimit, "uploadLimit": t.uploadLimit, "magnetURI": t.magnetURI,
      "priority": t.priority.rawValue, "ratioLimit": t.ratioLimit, "destination": t.destination, "notice": t.notice, "isComplete": t.isComplete,
      "isStalled": t.isStalled,
    ])
  }

  static func statistics(_ s: SessionStatistics) -> Object {
    object([
      "downloadRate": s.downloadRate, "uploadRate": s.uploadRate, "sessionDownloaded": s.sessionDownloaded, "sessionUploaded": s.sessionUploaded,
      "allTimeDownloaded": s.allTimeDownloaded, "allTimeUploaded": s.allTimeUploaded, "dhtNodes": s.dhtNodes, "listenPort": Int(s.listenPort),
      "isListening": s.isListening, "alternativeSpeedsActive": s.alternativeSpeedsActive, "isScheduleActive": s.isScheduleActive,
      "connectedPeers": s.connectedPeers,
    ])
  }

  static func details(_ d: TorrentDetails) -> Object {
    object([
      "snapshot": torrent(d.snapshot),
      "files": d.files.map { ["index": $0.index, "path": $0.path, "length": $0.length, "progress": $0.progress, "priority": $0.priority.rawValue] },
      "peers": d.peers.map { peer in
        object([
          "address": peer.address.description, "client": peer.client, "progress": peer.progress, "downloadRate": peer.downloadRate,
          "uploadRate": peer.uploadRate, "downloaded": peer.downloaded, "uploaded": peer.uploaded, "isEncrypted": peer.isEncrypted,
          "isIncoming": peer.isIncoming, "source": peer.source.rawValue, "isSnubbed": peer.isSnubbed, "isSeed": peer.isSeed,
          "connectedSince": peer.connectedSince.timeIntervalSince1970, "flags": peer.flags,
        ])
      },
      "trackers": encode(d.trackers),
      "pieces": d.pieces.map { pieces in
        [
          "pieceCount": pieces.pieceCount, "pieceLength": pieces.pieceLength, "verified": pieces.verifiedCount,
          "have": pieces.have.bytes.base64EncodedString(), "availability": pieces.availability.map(Int.init),
          "downloading": Dictionary(uniqueKeysWithValues: pieces.downloading.map { ("\($0.key)", $0.value) }),
        ] as Object
      },
      "events": d.events.map { ["date": $0.date.timeIntervalSince1970, "kind": $0.kind.rawValue, "message": $0.message] },
      "speedHistory": d.speedHistory.map { ["date": $0.date.timeIntervalSince1970, "download": $0.download, "upload": $0.upload] },
      "comment": d.comment, "createdBy": d.createdBy, "creationDate": d.creationDate?.timeIntervalSince1970, "pieceLength": d.pieceLength,
      "contentURL": d.contentURL?.path, "wastedBytes": d.wastedBytes, "hashFailures": d.hashFailures,
    ])
  }

  /// Never has anything that signs in.
  static func account(_ account: CloudAccount) -> Object {
    let shown = account.provider.fields.filter { !$0.isCredential && !account[$0].isEmpty }
    return [
      "id": account.id.uuidString, "provider": account.provider.rawValue, "name": account.name, "added": account.added.timeIntervalSince1970,
      "shown": Dictionary(uniqueKeysWithValues: shown.map { ($0.rawValue, account[$0]) }),
    ]
  }

  static func media(_ item: MediaItem) -> Object {
    var result = encode(item) as? Object ?? [:]
    result["bytesPerSecond"] = item.bytesPerSecond.isFinite ? item.bytesPerSecond : 0
    if let eta = item.eta, eta.isFinite { result["eta"] = eta }
    if let stream = item.stream { result["stream"] = stream }
    result["canPlay"] = item.canPlay
    if let lookup = item.lookup { result["lookup"] = lookup }
    if let error = item.error { result["errorMessage"] = error.message }
    return result
  }
}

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
  let values: JSON.Object

  init(_ data: Data) { values = (try? JSONSerialization.jsonObject(with: data)) as? JSON.Object ?? [:] }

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
    guard let value = values[key] as? JSON.Object else { return nil }
    // An empty one would be the system's own folder, where nothing can be saved.
    if let folder = value["folder"] as? String { return folder.isEmpty ? nil : .folder(URL(filePath: folder, directoryHint: .isDirectory)) }
    guard let cloud = value["cloud"] as? JSON.Object, let id = (cloud["account"] as? String).flatMap(UUID.init(uuidString:)) else { return nil }
    return .cloud(CloudLocation(account: id, path: cloud["path"] as? String ?? ""))
  }
  func priorities(_ key: String) -> [Int: FilePriority] {
    var result: [Int: FilePriority] = [:]
    for (index, value) in values[key] as? JSON.Object ?? [:] {
      if let index = Int(index), let priority = (value as? NSNumber).flatMap({ FilePriority(rawValue: $0.intValue) }) { result[index] = priority }
    }
    return result
  }
}

/// Tells the app that something happened.
enum Events {
  static func send(_ name: String, _ value: Any) {
    let data = JSON.data(value)
    data.withUnsafeBytes { bytes in
      guard let base = bytes.bindMemory(to: UInt8.self).baseAddress else { return }
      swirl_emit(name, base, bytes.count)
    }
  }
}
