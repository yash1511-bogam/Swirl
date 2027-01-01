import Foundation
@testable import TorrentCore
@testable import TorrentEngine

extension EngineFuzz {
  // MARK: Feeds

  /// An RSS or Atom feed, as its server sends it (FeedDocument): no more entries than it keeps, and numbers that are counts.
  static func feed(_ input: Data) throws {
    guard let document = try? FeedDocument.parse(input) else { return }
    guard document.entries.count <= FeedDocument.maximumEntries else { throw Violation("a feed of \(document.entries.count) entries was taken") }
    for entry in document.entries {
      guard (entry.size ?? 0) >= 0, (entry.seeds ?? 0) >= 0, (entry.peers ?? 0) >= 0 else {
        throw Violation("a feed's entry was taken with \(entry.size ?? 0) bytes, \(entry.seeds ?? 0) seeds and \(entry.peers ?? 0) peers")
      }
    }
  }

  /// A list of feeds to import (OPML): what's read and written again reads the same.
  static func opml(_ input: Data) throws {
    guard let feeds = try? OPML.parse(input) else { return }
    guard let again = try? OPML.parse(OPML.write(feeds, title: "Swirl")), again.map(\.url) == feeds.map(\.url) else {
      throw Violation("a list of \(feeds.count) feeds doesn't read the same once written")
    }
  }

  static var feedSeeds: [Data] {
    [
      """
      <?xml version="1.0"?><rss version="2.0" xmlns:torrent="http://xmlns.ezrss.it/0.1/"><channel><title>Films</title><ttl>60</ttl>
      <item><title>Sintel 1080p</title><link>https://example.org/sintel</link><guid>1</guid><pubDate>Fri, 02 Jan 2026 03:04:05 +0000</pubDate>
      <enclosure url="https://example.org/sintel.torrent" length="123456" type="application/x-bittorrent"/><category>Films</category></item>
      <item><title>Tears</title><torrent:magnetURI>magnet:?xt=urn:btih:c12fe1c06bba254a9dc9f519b335aa7c1367a88a</torrent:magnetURI>
      <torrent:contentLength>4567</torrent:contentLength><torrent:seeds>12</torrent:seeds><torrent:peers>3</torrent:peers></item></channel></rss>
      """,
      """
      <feed xmlns="http://www.w3.org/2005/Atom"><title>Linux</title><entry><title>Debian 13</title><id>urn:2</id><updated>2026-01-02T03:04:05Z</updated>
      <link rel="enclosure" href="https://example.org/debian.torrent"/><link href="https://example.org/debian"/></entry></feed>
      """,
      """
      <?xml version="1.0"?><!DOCTYPE r [<!ENTITY a "aaaaaaaaaa"><!ENTITY b "&a;&a;&a;&a;&a;&a;&a;&a;&a;&a;">]>
      <rss><channel><item><title>&b;</title><link>https://example.org/x.torrent</link></item></channel></rss>
      """,
      "<rss><channel><item><title>x</title><item><title>nested</title><link>magnet:?</link></item><size>99999999999999999999</size></item>",
    ].map { Data($0.utf8) }
  }

  static var opmlSeeds: [Data] {
    [
      """
      <?xml version="1.0"?><opml version="2.0"><head><title>Feeds</title></head><body><outline text="Films">
      <outline type="rss" text="Films" xmlUrl="https://example.org/films.xml" htmlUrl="https://example.org/"/></outline>
      <outline type="rss" text="Linux" xmlUrl="https://example.org/linux.xml"/></body></opml>
      """,
      "<opml><body><outline xmlUrl=\"feed://example.org/a\"/><outline xmlUrl=\"javascript:alert(1)\"/></body></opml>",
    ].map { Data($0.utf8) }
  }

  // MARK: Other apps' files

  /// Deluge's state, a Python pickle, as the import reads it. However the pickle shares and nests its values, what's read
  /// keeps to the limits: no more values, counted every time they're met, and no deeper than they allow.
  static func pickle(_ input: Data) throws {
    let limits = PickleReader.Limits(values: 100_000, depth: 32, memo: 10_000, line: 1 << 16)
    guard let root = try? PickleReader.read(input, limits: limits) else { return }
    var count = 0
    func walk(_ value: PickleValue, depth: Int) throws {
      count += 1
      guard count <= limits.values, depth <= limits.depth else { throw Violation("a pickle was read as more than \(limits.values) values or \(limits.depth) levels") }
      switch value {
      case .list(let items): for item in items { try walk(item, depth: depth + 1) }
      case .dict(let entries):
        for entry in entries {
          try walk(entry.key, depth: depth + 1)
          try walk(entry.value, depth: depth + 1)
        }
      // An object without a state gets an empty one that the reader doesn't count.
      case .object(_, let state): if state != .dict([]) { try walk(state, depth: depth + 1) }
      case .none, .bool, .int, .float, .string, .bytes: break
      }
    }
    try walk(root, depth: 0)
  }

  static var pickleSeeds: [Data] {
    [
      Data([0x80, 0x02, 0x7D, 0x71, 0x00, 0x58, 0x04, 0x00, 0x00, 0x00]) + Data("name".utf8) + Data([0x71, 0x01, 0x58, 0x01, 0x00, 0x00, 0x00, 0x61, 0x73, 0x2E]),
      Data("(dp0\nS'torrents'\np1\n(lp2\nI1\naI2\nas.".utf8),
      Data([0x80, 0x02, 0x63]) + Data("deluge.core.torrentmanager\nTorrentManagerState\n".utf8) + Data([0x71, 0x00, 0x29, 0x81, 0x7D, 0x62, 0x2E]),
    ]
  }

  // MARK: Routers

  /// What a router answers to port mapping: PCP and NAT-PMP datagrams, and the XML of UPnP devices, the input's first byte
  /// says which.
  static func router(_ input: Data) throws {
    guard let kind = input.first else { return }
    let rest = Data(input.dropFirst())
    switch kind % 3 {
    case 0: _ = PCP.parse(rest)
    case 1: _ = NATPMP.parse(rest)
    default: _ = RouterXML.parse(rest, limit: 1 << 16)
    }
  }

  static var routerSeeds: [Data] {
    // A PCP answer to MAP (RFC 6887): version, opcode, result, lifetime, epoch, and the mapping.
    var pcp = Data([2, 0x81, 0, 0])
    pcp.appendBE(UInt32(7200))
    pcp.appendBE(UInt32(1234))
    pcp.append(Data(count: 12 + 12))
    pcp.append(Data([6, 0, 0, 0, 0x1A, 0xE1, 0x1A, 0xE1]))
    pcp.append(Data(count: 10) + Data([0xFF, 0xFF, 203, 0, 113, 9]))
    // A NAT-PMP answer to mapping TCP (RFC 6886).
    var natpmp = Data([0, 0x82, 0, 0])
    natpmp.appendBE(UInt32(1234))
    natpmp.appendBE(UInt16(6881))
    natpmp.appendBE(UInt16(6881))
    natpmp.appendBE(UInt32(7200))
    let device = """
      <?xml version="1.0"?><root xmlns="urn:schemas-upnp-org:device-1-0"><device><deviceType>urn:schemas-upnp-org:device:InternetGatewayDevice:1</deviceType>
      <serviceList><service><serviceType>urn:schemas-upnp-org:service:WANIPConnection:1</serviceType><controlURL>/ctl/IPConn</controlURL></service>
      </serviceList></device></root>
      """
    return [Data([0]) + pcp, Data([1]) + natpmp, Data([2]) + Data(device.utf8), Data([2]) + Data("<!DOCTYPE x><x/>".utf8)]
  }

  // MARK: HTTP trackers

  /// An HTTP tracker's answer as the engine's own connections read it (TrackerHTTP.swift), in pieces whose size the first
  /// byte says, and then unpacked.
  static func httpAnswer(_ input: Data) throws {
    guard let first = input.first else { return }
    let bytes = Data(input.dropFirst()), piece = Int(first % 64) + 1, limit = 1 << 12
    var reader = HTTPResponseReader(bodyLimit: limit)
    var start = 0
    while start < bytes.count {
      let end = min(start + piece, bytes.count)
      guard (try? reader.take(Data(bytes[start..<end]))) != nil else { return }
      start = end
    }
    if !reader.isComplete { _ = try? reader.end() }
    guard reader.body.count <= limit else { throw Violation("an answer's body went beyond its limit") }
    guard reader.isComplete, let head = reader.head else { return }
    guard (100...599).contains(head.status), head.fields.count <= HTTPResponseHead.fieldLimit else { throw Violation("a head that can't be one got through") }
    if let unpacked = try? TrackerHTTP.unpacked(reader.body, head: head, limit: limit), unpacked.count > limit {
      throw Violation("an answer unpacked to more than its limit")
    }
  }

  static var httpAnswerSeeds: [Data] {
    [
      Data([7]) + Data("HTTP/1.1 200 OK\r\nContent-Length: 27\r\n\r\nd8:intervali1800e5:peers0:e".utf8),
      Data([2]) + Data("HTTP/1.1 100 Continue\r\n\r\nHTTP/1.1 200 OK\r\nTransfer-Encoding: chunked\r\n\r\n5;x=1\r\nd8:in\r\n0\r\nT: 1\r\n\r\n".utf8),
      Data([63]) + Data("HTTP/1.0 302 Found\r\nLocation: /elsewhere\r\n\r\n".utf8),
    ]
  }
}
