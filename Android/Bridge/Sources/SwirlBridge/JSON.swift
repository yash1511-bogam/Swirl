import CloudStorage
import Foundation
import MediaKit
import NetworkRoute
#if os(Android)
import SwirlJNI
#endif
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
      "connectedPeers": t.connectedPeers, "swarmSeeds": t.swarmSeeds, "swarmLeechers": t.swarmLeechers,
      "swarmEstimate": t.swarmEstimate.map { ["seeds": $0.seeds, "peers": $0.peers] }, "uploadedTotal": t.uploadedTotal,
      "downloadedTotal": t.downloadedTotal, "ratio": t.ratio, "addedDate": t.addedDate.timeIntervalSince1970,
      "completedDate": t.completedDate?.timeIntervalSince1970, "savePath": t.savePath, "errorMessage": t.errorMessage, "isPrivate": t.isPrivate,
      "labels": t.labels, "trackerHosts": t.trackerHosts, "isSequential": t.isSequential, "isForceStarted": t.isForceStarted,
      "queuePosition": t.queuePosition, "availability": t.availability, "infoHashV1": t.infoHashV1, "infoHashV2": t.infoHashV2,
      "version": t.version?.rawValue, "downloadLimit": t.downloadLimit, "uploadLimit": t.uploadLimit, "magnetURI": t.magnetURI,
      "priority": t.priority.rawValue, "ratioLimit": t.ratioLimit, "seedTimeLimitMinutes": t.seedTimeLimitMinutes, "destination": t.destination,
      "notice": t.notice, "isComplete": t.isComplete,
      "isStalled": t.isStalled, "category": t.category, "afterwards": t.afterwards.map(afterwards), "waitReason": t.waitReason.map(reason),
      "check": t.check.map(check), "sending": t.sending.map(sending), "isSuperSeeding": t.isSuperSeeding, "superSeeds": t.superSeeds,
      "connectedPartialSeeds": t.connectedPartialSeeds, "cloudSeeding": t.cloudSeeding.map { encode($0) },
    ])
  }

  static func statistics(_ s: SessionStatistics) -> Object {
    object([
      "downloadRate": s.downloadRate, "uploadRate": s.uploadRate, "sessionDownloaded": s.sessionDownloaded, "sessionUploaded": s.sessionUploaded,
      "allTimeDownloaded": s.allTimeDownloaded, "allTimeUploaded": s.allTimeUploaded, "dhtNodes": s.dhtNodes, "dhtNodesIPv4": s.dhtNodesIPv4,
      "dhtNodesIPv6": s.dhtNodesIPv6, "dhtReadOnly": s.dhtReadOnly, "listenPort": Int(s.listenPort),
      "isListening": s.isListening, "alternativeSpeedsActive": s.alternativeSpeedsActive, "isScheduleActive": s.isScheduleActive,
      "connectedPeers": s.connectedPeers, "waiting": s.waiting.map(reason), "activePlans": s.activePlans,
      "nextPlanChange": s.nextPlanChange?.timeIntervalSince1970, "mobileData": s.mobileData.map { encode($0) }, "route": route(s.route),
      "portMapping": portMapping(s.portMapping), "utp": utp(s.utp), "holepunch": holepunch(s.holepunch), "blocklist": blocklist(s.blocklist),
      "uploadSpeed": s.uploadSpeed.map { encode($0) }, "reachability": reachability(s.reachability),
    ])
  }

  /// Whether peers may connect, and what of the route waits or is off, with its words.
  static func route(_ r: SessionRoute) -> Object {
    [
      "acceptsIncoming": r.acceptsIncoming,
      "problems": r.problems.map { ["kind": $0.kind.rawValue, "transport": $0.transport.rawValue, "message": $0.message, "isWaiting": $0.isWaiting] as Object },
    ]
  }

  static func details(_ d: TorrentDetails) -> Object {
    object([
      "snapshot": torrent(d.snapshot),
      "files": d.files.map {
        object([
          "index": $0.index, "path": $0.path, "length": $0.length, "progress": $0.progress, "priority": $0.priority.rawValue, "check": $0.check?.rawValue,
        ])
      },
      "peers": d.peers.map { peer in
        object([
          "address": peer.address.description, "client": peer.client, "progress": peer.progress, "downloadRate": peer.downloadRate,
          "uploadRate": peer.uploadRate, "downloaded": peer.downloaded, "uploaded": peer.uploaded, "isEncrypted": peer.isEncrypted,
          "isIncoming": peer.isIncoming, "source": peer.source.rawValue, "isSnubbed": peer.isSnubbed, "isSeed": peer.isSeed,
          "connectedSince": peer.connectedSince.timeIntervalSince1970, "flags": peer.flags, "isUTP": peer.transport == .utp,
          "isPartialSeed": peer.isPartialSeed,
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
      "events": d.events.map { ["date": $0.date.timeIntervalSince1970, "kind": $0.kind.rawValue, "message": $0.message] as Object },
      "speedHistory": d.speedHistory.map { ["date": $0.date.timeIntervalSince1970, "download": $0.download, "upload": $0.upload] },
      "comment": d.comment, "createdBy": d.createdBy, "creationDate": d.creationDate?.timeIntervalSince1970, "pieceLength": d.pieceLength,
      "contentURL": d.contentURL?.path, "wastedBytes": d.wastedBytes, "hashFailures": d.hashFailures,
      "webSeeds": d.webSeeds.map(webSeed), "webSeedsAreOff": d.webSeedsAreOff,
    ])
  }

  /// Never has anything that signs in. One of a service Swirl no longer works with keeps the name it was saved with, as earlier
  /// versions know it, and `retired` says so in words.
  static func account(_ account: CloudAccount) -> Object {
    let shown = account.provider.fields.filter { !$0.isCredential && !account[$0].isEmpty }
    return object([
      "id": account.id.uuidString, "provider": account.retired?.kind ?? account.provider.rawValue, "name": account.name,
      "added": account.added.timeIntervalSince1970, "shown": Dictionary(uniqueKeysWithValues: shown.map { ($0.rawValue, account[$0]) }),
      "retired": account.retired?.problem, "encryption": encryption(account), "ssh": secureShell(account),
    ])
  }

  static func media(_ item: MediaItem) -> Object {
    var result = encode(item) as? Object ?? [:]
    result["bytesPerSecond"] = item.bytesPerSecond.isFinite ? item.bytesPerSecond : 0
    if let eta = item.eta, eta.isFinite { result["eta"] = eta }
    if let stream = item.stream { result["stream"] = stream }
    result["canPlay"] = item.canPlay
    // For one list with web downloads, the newest first.
    result["addedAt"] = item.added.timeIntervalSince1970
    if let lookup = item.lookup { result["lookup"] = lookup }
    if let error = item.error { result["errorMessage"] = error.message }
    return result
  }
}

/// Tells the app that something happened.
enum Events {
  /// Android's go to Kotlin; elsewhere, to the program that hosts the engine (`EngineHost`).
  static func send(_ name: String, _ value: Any) {
    let data = JSON.data(value)
    #if os(Android)
    data.withUnsafeBytes { bytes in
      guard let base = bytes.bindMemory(to: UInt8.self).baseAddress else { return }
      swirl_emit(name, base, bytes.count)
    }
    #elseif canImport(AppKit)
    // The Mac's app and background part host the engine only for paired devices (Engine+Hosted.swift).
    HostedEvents.emit(name, data)
    #else
    EngineHost.emit(name, data)
    #endif
  }
}
