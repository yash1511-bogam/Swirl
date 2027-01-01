import Foundation
import RemoteKit
import Testing
import TorrentCore
import TorrentEngine
@testable import RemoteModel

/// The JSON here is what the Android bridge's encoders write (Android/Bridge/Sources/SwirlBridge/JSON*.swift) and a server
/// sends, member for member. When an encoder changes, its shape here changes with it.
enum Shapes {
  static let id = "0123456789abcdef0123456789abcdef01234567"
  static let other = "fedcba9876543210fedcba9876543210fedcba98"

  /// `JSON.torrent`, with every member the bridge writes, and one from a newer server.
  static func torrent(id: String = id, name: String = "Ubuntu 26.04", activity: String = "downloading", extra: String = "") -> String {
    """
    {"id":"\(id)","name":"\(name)","activity":"\(activity)","hasMetadata":true,"progress":0.724,"checkProgress":0.5,
    "wantedSize":6420000000,"totalSize":6500000000,"completedSize":4648080000,"downloadRate":18400000,"uploadRate":1240000.5,"eta":96.5,
    "connectedSeeds":38,"connectedPeers":12,"swarmSeeds":2841,"swarmLeechers":312,"swarmEstimate":{"seeds":3000,"peers":400},
    "uploadedTotal":371846400,"downloadedTotal":4648080000,"ratio":0.08,"addedDate":1767225600,"completedDate":1767229200,
    "savePath":"/srv/downloads","errorMessage":"Tracker timed out","isPrivate":false,"labels":["Linux","ISO"],
    "trackerHosts":["tracker.opentrackr.org"],"isSequential":true,"isForceStarted":false,"queuePosition":3,"availability":3.42,
    "infoHashV1":"\(id)","version":"hybrid","downloadLimit":1048576,"uploadLimit":65536,"magnetURI":"magnet:?xt=urn:btih:\(id)",
    "priority":8,"ratioLimit":2.5,"destination":"0E7A1B2C-0000-4000-8000-000000000001/Linux","notice":"Waiting for the queue",
    "isComplete":false,"isStalled":false,"category":"linux",
    "afterwards":{"step":"unpack","done":1,"total":3,"progress":0.25,"isWaiting":false,"problems":["Can’t unpack part 2"],"results":["Renamed"]},
    "waitReason":{"kind":"queue","slot":"download","limit":5,"message":"Other downloads go first. At the same time: 5"},
    "check":{"kind":"full","progress":0.5,"remaining":12,"rate":100000000,"isPaused":false,"isWaiting":true},
    "sending":{"sentSize":100,"totalSize":200,"rate":10,"eta":10,"places":2,"keepsCopy":true,"waiting":3,"capacity":4,"bufferSize":5,
    "pace":6,"problem":"temporary","retryAt":1767225700},
    "isSuperSeeding":true,"superSeeds":true,"connectedPartialSeeds":2,
    "cloudSeeding":{"isOn":true,"canRead":true,"offered":10,"pieces":20,"fromDevice":2,"readThisMonth":1000,"monthlyLimit":5000,"changedFiles":1},
    "fromTheFuture":{"anything":[1,2,3]}\(extra)}
    """
  }

  /// `JSON.statistics`, with the parts that only the settings pages read.
  static let statistics = """
    {"downloadRate":18400000,"uploadRate":1240000,"sessionDownloaded":1000,"sessionUploaded":2000,"allTimeDownloaded":3000,
    "allTimeUploaded":4000,"dhtNodes":312,"dhtNodesIPv4":300,"dhtNodesIPv6":12,"dhtReadOnly":false,"listenPort":51413,"isListening":true,
    "alternativeSpeedsActive":true,"isScheduleActive":false,"connectedPeers":50,"activePlans":["night"],"nextPlanChange":1767229200,
    "waiting":{"kind":"timePlan","until":1767229200,"message":"A time plan pauses transfers"},
    "route":{"acceptsIncoming":true,"problems":[]},"portMapping":{"phase":"mapped","localPort":51413},"utp":{"isOn":true},
    "holepunch":{"isOn":true},"blocklist":{"lists":[],"ipv4Ranges":0},"reachability":{"verdict":"open","lines":[]}}
    """

  static func update(_ torrents: [String], statistics: String = statistics) -> String {
    """
    {"torrents":[\(torrents.joined(separator: ","))],"statistics":\(statistics),
    "labels":[{"name":"ISO","count":1},{"name":"Linux","count":1}],"trackers":[{"host":"tracker.opentrackr.org","count":1}]}
    """
  }

  /// `JSON.details`.
  static let details = """
    {"snapshot":\(torrent()),
    "files":[{"index":0,"path":["Ubuntu","ubuntu.iso"],"length":6420000000,"progress":0.72,"priority":4},
    {"index":1,"path":["Ubuntu","SHA256SUMS"],"length":1200,"progress":1,"priority":0,"check":"checked"}],
    "peers":[{"address":"203.0.113.20:51000","client":"qBittorrent 5.1.2","progress":1,"downloadRate":100,"uploadRate":0,"downloaded":10,
    "uploaded":0,"isEncrypted":true,"isIncoming":false,"source":"dht","isSnubbed":false,"isSeed":true,"connectedSince":1767225600,
    "flags":"dEH","isUTP":true,"isPartialSeed":false},
    {"address":"[2001:db8::1]:6881","client":"Transmission 4.1","progress":0.5,"downloadRate":0,"uploadRate":200,"downloaded":0,"uploaded":20,
    "isEncrypted":false,"isIncoming":true,"source":"incoming","isSnubbed":false,"isSeed":false,"connectedSince":1767225000,"flags":"UI",
    "isUTP":false,"isPartialSeed":false},
    {"address":"not an address","client":"","progress":0,"connectedSince":1767225000}],
    "trackers":[{"url":"udp://tracker.opentrackr.org:1337/announce","tier":0,"state":"working","seeders":2841,"leechers":312,
    "peersReceived":74,"lastAnnounce":1767225300,"nextAnnounce":1767227100,"responseTime":0.084,"hasLogin":false,"downloaded":1204,
    "families":[{"family":"ipv4","state":"working","peersReceived":61},{"family":"ipv6","state":"failed","peersReceived":0,"message":"No route"}]},
    {"url":"https://torrent.example.org/announce","tier":1,"state":"failed","peersReceived":0,"message":"Connection timed out","hasLogin":true,
    "families":[]}],
    "pieces":{"pieceCount":10,"pieceLength":16384,"verified":3,"have":"4AA=","availability":[1,2,3,4,5,6,7,8,9,10],"downloading":{"3":0.5}},
    "events":[{"date":1767225600,"kind":"info","message":"Added"},{"date":1767225660,"kind":"warning","message":"Tracker timed out"}],
    "speedHistory":[{"date":1767225600,"download":100,"upload":50},{"date":1767225602.5,"download":120.5,"upload":0}],
    "comment":"Official release image.","createdBy":"mktorrent 1.1","creationDate":1767000000,"pieceLength":16384,
    "contentURL":"/srv/downloads/Ubuntu","wastedBytes":1024,"hashFailures":1,
    "webSeeds":[{"url":"https://mirror.example/ubuntu/","host":"mirror.example","kind":"files","origin":"torrent","isEnabled":true,
    "state":"downloading","stateText":"Downloading","downloadRate":1000,"downloaded":5000,"connections":2},
    {"url":"https://mirror.example/x","kind":"somethingNew","state":"idle"}],
    "webSeedsAreOff":false}
    """

  static func parse(_ text: String) throws -> JSONValue { try JSONValue(parsing: Data(text.utf8)) }
}

@Suite("Reading the bridge's JSON from a server")
struct DecodingTests {
  @Test func readsEveryMemberOfATransfer() throws {
    let list = try RemoteDecoding.transfers(try Shapes.parse(Shapes.update([Shapes.torrent()])))
    #expect(list.unreadable == 0)
    let t = try #require(list.torrents.first)
    #expect(t.id == TorrentID(rawValue: Shapes.id))
    #expect(t.name == "Ubuntu 26.04")
    #expect(t.activity == .downloading)
    #expect(t.hasMetadata)
    #expect(t.progress == 0.724)
    #expect(t.checkProgress == 0.5)
    #expect(t.wantedSize == 6_420_000_000 && t.totalSize == 6_500_000_000 && t.completedSize == 4_648_080_000)
    #expect(t.downloadRate == 18_400_000 && t.uploadRate == 1_240_000.5)
    #expect(t.eta == 96.5)
    #expect(t.connectedSeeds == 38 && t.connectedPeers == 12 && t.swarmSeeds == 2_841 && t.swarmLeechers == 312)
    #expect(t.swarmEstimate == SwarmEstimate(seeds: 3_000, peers: 400))
    #expect(t.uploadedTotal == 371_846_400 && t.downloadedTotal == 4_648_080_000 && t.ratio == 0.08)
    #expect(t.addedDate == Date(timeIntervalSince1970: 1_767_225_600))
    #expect(t.completedDate == Date(timeIntervalSince1970: 1_767_229_200))
    #expect(t.savePath == "/srv/downloads")
    #expect(t.errorMessage == "Tracker timed out")
    #expect(!t.isPrivate)
    #expect(t.labels == ["Linux", "ISO"])
    #expect(t.trackerHosts == ["tracker.opentrackr.org"])
    #expect(t.isSequential && !t.isForceStarted)
    #expect(t.queuePosition == 3 && t.availability == 3.42)
    #expect(t.infoHashV1 == Shapes.id && t.infoHashV2 == nil && t.version == .hybrid)
    #expect(t.downloadLimit == 1_048_576 && t.uploadLimit == 65_536)
    #expect(t.magnetURI == "magnet:?xt=urn:btih:\(Shapes.id)")
    #expect(t.priority == .highest && t.ratioLimit == 2.5)
    #expect(t.destination == "0E7A1B2C-0000-4000-8000-000000000001/Linux")
    #expect(t.notice == "Waiting for the queue" && t.category == "linux")
    #expect(t.afterwards?.step == .unpack && t.afterwards?.done == 1 && t.afterwards?.total == 3 && t.afterwards?.progress == 0.25)
    #expect(t.afterwards?.problems == ["Can’t unpack part 2"] && t.afterwards?.results == ["Renamed"])
    #expect(t.waitReason == .queue(.download, limit: 5))
    #expect(t.check == CheckStatus(kind: .full, progress: 0.5, remaining: 12, rate: 100_000_000, isPaused: false, isWaiting: true))
    #expect(
      t.sending
        == SendingProgress(
          sentSize: 100, totalSize: 200, rate: 10, eta: 10, places: 2, keepsCopy: true, waiting: 3, capacity: 4, bufferSize: 5, pace: 6, problem: .temporary,
          retryAt: Date(timeIntervalSince1970: 1_767_225_700)))
    #expect(t.isSuperSeeding && t.superSeeds && t.connectedPartialSeeds == 2)
    #expect(
      t.cloudSeeding == CloudSeedingStatus(isOn: true, canRead: true, offered: 10, pieces: 20, fromDevice: 2, readThisMonth: 1_000, monthlyLimit: 5_000, changedFiles: 1))
  }

  @Test func readsTheStatistics() throws {
    let s = try RemoteDecoding.statistics(try Shapes.parse(Shapes.statistics))
    #expect(s.downloadRate == 18_400_000 && s.uploadRate == 1_240_000)
    #expect(s.sessionDownloaded == 1_000 && s.sessionUploaded == 2_000 && s.allTimeDownloaded == 3_000 && s.allTimeUploaded == 4_000)
    #expect(s.dhtNodes == 312 && s.dhtNodesIPv4 == 300 && s.dhtNodesIPv6 == 12 && !s.dhtReadOnly)
    #expect(s.listenPort == 51_413 && s.isListening && s.alternativeSpeedsActive && !s.isScheduleActive && s.connectedPeers == 50)
    #expect(s.activePlans == ["night"] && s.nextPlanChange == Date(timeIntervalSince1970: 1_767_229_200))
    #expect(s.waiting == .timePlan(until: Date(timeIntervalSince1970: 1_767_229_200)))
  }

  @Test func whatIsMissingIsNothingAndWhatIsUnknownIsLeftAlone() throws {
    // The least a transfer has: no optional members at all.
    let least = """
      {"id":"\(Shapes.other)","name":"Least","activity":"seeding","hasMetadata":true,"progress":1,"wantedSize":10,"totalSize":10,
      "completedSize":10,"downloadRate":0,"uploadRate":0,"connectedSeeds":0,"connectedPeers":0,"uploadedTotal":0,"downloadedTotal":10,
      "ratio":0,"addedDate":1767225600,"savePath":"/srv","isPrivate":true,"labels":[],"trackerHosts":[],"isSequential":false,
      "isForceStarted":false,"queuePosition":0,"magnetURI":"magnet:?xt=urn:btih:\(Shapes.other)","priority":2,"eta":null}
      """
    let list = try RemoteDecoding.transfers(try Shapes.parse(Shapes.update([least], statistics: "{}")))
    let t = try #require(list.torrents.first)
    #expect(t.activity == .seeding && t.isPrivate && t.priority == .normal)
    #expect(t.eta == nil && t.check == nil && t.sending == nil && t.waitReason == nil && t.swarmEstimate == nil && t.category == nil)
    #expect(!t.isSuperSeeding && t.connectedPartialSeeds == 0)
    #expect(list.statistics == SessionStatistics())
  }

  @Test func aTransferThatCantBeReadDoesntTakeTheOthersWithIt() throws {
    let wrongKind = Shapes.torrent(id: Shapes.other).replacingOccurrences(of: "\"progress\":0.724", with: "\"progress\":\"0.724\"")
    let notAnID = Shapes.torrent(id: "../../etc/passwd")
    let unknownState = Shapes.torrent(id: "1111111111111111111111111111111111111111", activity: "teleporting")
    let twice = Shapes.torrent()
    let list = try RemoteDecoding.transfers(try Shapes.parse(Shapes.update([Shapes.torrent(), wrongKind, notAnID, unknownState, twice, "17", "null"])))
    #expect(list.torrents.map(\.id.rawValue) == [Shapes.id, "1111111111111111111111111111111111111111"])
    // A state that this version doesn't know is shown as stopped, rather than the transfer being hidden.
    #expect(list.torrents.last?.activity == .stopped)
    #expect(list.unreadable == 5)
  }

  @Test func optionalMembersHaveToHaveTheirKindToo() throws {
    for (member, bad) in [("eta", "\"soon\""), ("labels", "[1,2]"), ("swarmEstimate", "[]"), ("completedDate", "1e30"), ("downloadLimit", "1.5")] {
      let text = Shapes.torrent().replacingOccurrences(of: "\"\(member)\":", with: "\"was\(member)\":")
        .replacingOccurrences(of: "\"fromTheFuture\"", with: "\"\(member)\":\(bad),\"fromTheFuture\"")
      #expect(throws: RemoteDecodingError.self, "\(member): \(bad)") { try RemoteDecoding.snapshot(try Shapes.parse(text)) }
    }
  }

  @Test func readsTheDetails() throws {
    let d = try RemoteDecoding.details(try Shapes.parse(Shapes.details))
    #expect(d.snapshot.id == TorrentID(rawValue: Shapes.id))
    #expect(d.files.count == 2)
    #expect(d.files[0].path == ["Ubuntu", "ubuntu.iso"] && d.files[0].length == 6_420_000_000 && d.files[0].priority == .normal)
    #expect(d.files[1].priority == .skip && d.files[1].check == .checked && d.files[1].progress == 1)
    // The address that can't be one is left out.
    #expect(d.peers.count == 2)
    let seed = d.peers[0]
    #expect(seed.address == PeerAddress(host: "203.0.113.20", port: 51_000) && seed.client == "qBittorrent 5.1.2" && seed.isSeed)
    #expect(seed.transport == .utp && seed.source == .dht && seed.isEncrypted)
    // "d": interested, and choked.
    #expect(seed.amInterested && seed.isChokingUs && !seed.isInterestedInUs && seed.amChoking)
    #expect(seed.flags == "dEH")
    let leech = d.peers[1]
    #expect(leech.address == PeerAddress(host: "2001:db8::1", port: 6_881) && leech.isIncoming && leech.transport == .tcp)
    #expect(!leech.amInterested && leech.isInterestedInUs && !leech.amChoking)
    #expect(leech.flags == "UI")
    #expect(d.trackers.count == 2)
    #expect(d.trackers[0].state == .working && d.trackers[0].seeders == 2_841 && d.trackers[0].peersReceived == 74 && d.trackers[0].downloaded == 1_204)
    #expect(d.trackers[0].families.map(\.family) == [.ipv4, .ipv6] && d.trackers[0].families[1].message == "No route")
    #expect(d.trackers[1].tier == 1 && d.trackers[1].state == .failed && d.trackers[1].hasLogin && d.trackers[1].message == "Connection timed out")
    let pieces = try #require(d.pieces)
    #expect(pieces.pieceCount == 10 && pieces.pieceLength == 16_384 && pieces.verifiedCount == 3)
    #expect(pieces.have[0] && pieces.have[2] && !pieces.have[3])
    #expect(pieces.availability == [1, 2, 3, 4, 5, 6, 7, 8, 9, 10] && pieces.downloading == [3: 0.5])
    #expect(d.events.map(\.message) == ["Added", "Tracker timed out"] && d.events[1].kind == .warning)
    #expect(d.speedHistory.count == 2 && d.speedHistory[1].download == 120.5)
    #expect(d.comment == "Official release image." && d.createdBy == "mktorrent 1.1" && d.pieceLength == 16_384)
    #expect(d.creationDate == Date(timeIntervalSince1970: 1_767_000_000))
    // A path on the server is no file on this device.
    #expect(d.contentURL == nil)
    #expect(d.wastedBytes == 1_024 && d.hashFailures == 1)
    // The web seed of a kind this version doesn't know is left out.
    #expect(d.webSeeds.count == 1 && d.webSeeds[0].state == .downloading && d.webSeeds[0].connections == 2 && d.webSeeds[0].host == "mirror.example")
  }

  @Test func aPieceMapThatDoesntAddUpIsLeftOut() throws {
    for broken in [
      "\"have\":\"4AA=\"": "\"have\":\"4AE=\"",  // a bit beyond the last piece
      "\"availability\":[1,2,3,4,5,6,7,8,9,10]": "\"availability\":[1,2]",
      "\"downloading\":{\"3\":0.5}": "\"downloading\":{\"30\":0.5}",
      "\"pieceCount\":10": "\"pieceCount\":99999999999",
    ] {
      let d = try RemoteDecoding.details(try Shapes.parse(Shapes.details.replacingOccurrences(of: broken.key, with: broken.value)))
      #expect(d.pieces == nil, "\(broken.value)")
      #expect(d.files.count == 2)
    }
  }

  @Test func hostileShapesAreRefused() throws {
    #expect(throws: RemoteDecodingError.self) { try RemoteDecoding.transfers(.array([])) }
    #expect(throws: RemoteDecodingError.self) { try RemoteDecoding.transfers(["torrents": "all of them"]) }
    #expect(throws: RemoteDecodingError.self) { try RemoteDecoding.details(["snapshot": .null]) }
    // More transfers than any library has.
    let many = JSONValue.object(["torrents": .array(Array(repeating: .integer(1), count: RemoteDecoding.maximumTransfers + 1))])
    #expect(throws: RemoteDecodingError.self) { try RemoteDecoding.transfers(many) }
    // A path with more parts than a file can have.
    let deep = Shapes.details.replacingOccurrences(of: "\"path\":[\"Ubuntu\",\"SHA256SUMS\"]", with: "\"path\":[" + Array(repeating: "\"a\"", count: 600).joined(separator: ",") + "]")
    #expect(throws: RemoteDecodingError.self) { try RemoteDecoding.details(try Shapes.parse(deep)) }
    #expect(RemoteDecoding.peerAddress("[::1]") == nil && RemoteDecoding.peerAddress("host:0") == nil && RemoteDecoding.peerAddress(":80") == nil)
    #expect(RemoteDecoding.peerAddress("1.2.3.4:65536") == nil && RemoteDecoding.peerAddress("1:2:3") == nil)
  }

  @Test func addingSendsTheBridgesArguments() {
    var options = RemoteAddOptions()
    #expect(options.arguments == ["paused": false, "sequential": false, "priority": 2, "skipHashCheck": false])
    options.place = .folder("/srv/films")
    options.category = .noCategory
    options.startPaused = true
    options.labels = ["Film"]
    options.priority = .high
    options.filePriorities = [2: .skip, 0: .high]
    #expect(
      options.arguments == [
        "paused": true, "sequential": false, "priority": 4, "skipHashCheck": false, "labels": ["Film"], "filePriorities": ["0": 6, "2": 0],
        "save": ["folder": "/srv/films"], "placeIsChosen": true, "category": "",
      ])
    let account = UUID()
    options.place = .cloud(account: account, path: "Films")
    options.category = .category("films")
    #expect(options.arguments["save"] == ["cloud": ["account": .string(account.uuidString), "path": "Films"]])
    #expect(options.arguments["category"] == "films")
  }

  @Test func readsTheServersChoicesForAdding() throws {
    let account = UUID()
    let settings: JSONValue = ["downloadFolderPath": "/srv/downloads", "downloadCloud": ["account": .string(account.uuidString), "path": "In"]]
    let categories: JSONValue = [
      "settings": ["categories": [["id": "films", "name": "Films"], ["id": "", "name": "Nameless"], ["name": "No ID"], ["id": "music"]]], "counts": [:],
    ]
    let choices = AddingChoices.read(settings: settings, categories: categories)
    #expect(choices.folder == "/srv/downloads")
    #expect(choices.cloud == AddingChoices.CloudPlace(account: account, path: "In"))
    #expect(choices.categories.map(\.id) == ["films", "music"] && choices.categories.map(\.name) == ["Films", "music"])
    #expect(AddingChoices.read(settings: "nonsense", categories: nil) == AddingChoices())
  }
}
