// Small measurements of what the engine keeps to itself: RC4 and the Diffie-Hellman of Message Stream Encryption, the wire
// protocol's messages, the DHT's routing, and a blocklist of a million ranges. It needs the engine built with `-enable-testing`, which run.sh does in a
// build folder of its own, so that the scenarios still measure the engine as the apps have it.
#if SWIRL_INTERNALS
@testable import TorrentEngine
import BenchKit
import Darwin
import Foundation

func internals() -> [MicroBenchmark] {
  let block = Data.random(count: 16 * 1024)
  let key = Data.random(count: 20)
  var rc4 = RC4(key: key)
  let privateKey = Data.random(count: 20)
  let publicKey = MSE.modulus.power(Data([2]), privateKey)
  let piece = Data(PeerMessage.piece(index: 7, begin: 16_384, block: block).encoded().dropFirst(4))
  let request = Data(PeerMessage.request(BlockRequest(piece: 7, offset: 16_384, length: 16_384)).encoded().dropFirst(4))
  let handshake = Handshake.ours(infoHash: key, peerID: PeerIdentity.generate(), supportsV2: false).encoded()
  var nodes = Data()
  for index in 0..<8 { nodes += Data.random(count: 20) + Data([10, 0, 0, UInt8(index + 1), 0x1A, 0xE1]) }
  // A routing table as full as it gets: 8 nodes in every bucket that can hold as many, on a local network, where no limit
  // per network applies.
  let table: RoutingTable = {
    var table = RoutingTable(ownID: Data.random(count: 20), family: .ipv4)
    for bucket in 0..<RoutingTable.bucketCount {
      for slot in 0..<RoutingTable.k {
        let address = PeerAddress(host: "10.\(bucket).\(slot).1", port: 6881)
        table.heard(table.randomID(inBucket: bucket), at: address, answered: true, now: .zero, fits: true)
      }
    }
    return table
  }()
  let target = Data.random(count: 20)
  // One of its nodes, heard from again: what every message from a known node does to the table.
  var updating = table
  let known = table.nodes[table.nodes.count / 2]
  return [
    MicroBenchmark("internal-rc4-16k", bytesPerOperation: block.count) { blackHole(rc4.process(block)) },
    MicroBenchmark("internal-rc4-setup") {
      // What every encrypted connection does twice.
      var cipher = RC4(key: key)
      cipher.discard(1_024)
      blackHole(cipher)
    },
    MicroBenchmark("internal-mse-keypair") { blackHole(MSE.modulus.power(Data([2]), privateKey)) },
    MicroBenchmark("internal-mse-secret") { blackHole(MSE.modulus.power(publicKey, privateKey)) },
    MicroBenchmark("internal-wire-decode-piece", bytesPerOperation: block.count) { blackHole(try? PeerMessage.decode(piece)) },
    MicroBenchmark("internal-wire-encode-piece", bytesPerOperation: block.count) {
      blackHole(PeerMessage.piece(index: 7, begin: 16_384, block: block).encoded())
    },
    MicroBenchmark("internal-wire-decode-request") { blackHole(try? PeerMessage.decode(request)) },
    MicroBenchmark("internal-handshake-decode") { blackHole(try? Handshake.decode(handshake)) },
    MicroBenchmark("internal-dht-parse-nodes") { blackHole(DHTNode.parseNodes(nodes)) },
    // The routing table's search for the nodes nearest to a target, which every question from another node asks for.
    MicroBenchmark("internal-dht-closest-1280") { blackHole(table.closest(to: target, count: 8)) },
    MicroBenchmark("internal-dht-heard") { blackHole(updating.heard(known.id, at: known.address, answered: true, now: .seconds(60), fits: true)) },
  ]
}

/// A blocklist of a million ranges, as large as the usual ones, prepared and asked the way the engine does it. Its file
/// is made once, in a folder of its own that goes afterwards.
func blocklists(in folder: URL) throws -> [MicroBenchmark] {
  try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
  let list = folder.appending(path: "million.p2p")
  var text = Data()
  text.reserveCapacity(40 << 20)
  for index in 0..<1_000_000 {
    let start = UInt32(index) << 12
    let first = "\(start >> 24).\(start >> 16 & 0xFF).\(start >> 8 & 0xFF)"
    text.append(contentsOf: "Range \(index):\(first).0-\(first).255\n".utf8)
  }
  try text.write(to: list)
  let tableURL = folder.appending(path: "million.table")
  var reading = try BlocklistParser.read(fileAt: list)
  reading.ranges.merge()
  _ = try AddressTable.write(reading.ranges, entries: reading.entries, to: tableURL)
  let table = try AddressTable.open(tableURL)
  // Half of them on the list and half between its ranges, in an order the processor can't learn.
  var hosts: [String] = []
  var seed: UInt64 = 0x5EED
  for _ in 0..<4_096 {
    seed = seed &* 6_364_136_223_846_793_005 &+ 1_442_695_040_888_963_407
    let index = UInt32(truncatingIfNeeded: seed >> 33) % 1_000_000
    let value: UInt32 = (index << 12) + (seed & 1 == 0 ? 7 : 1_000)
    hosts.append("\(value >> 24).\(value >> 16 & 0xFF).\(value >> 8 & 0xFF).\(value & 0xFF)")
  }
  var position = 0
  return [
    // What importing or updating a list does before it's used: read it, merge its ranges, write its table and open it.
    MicroBenchmark("internal-blocklist-load-1m", bytesPerOperation: text.count) {
      guard var again = try? BlocklistParser.read(fileAt: list) else { return }
      again.ranges.merge()
      _ = try? AddressTable.write(again.ranges, entries: again.entries, to: tableURL)
      blackHole(try? AddressTable.open(tableURL))
    },
    // What every start does with a list that's prepared already.
    MicroBenchmark("internal-blocklist-open-1m") { blackHole(try? AddressTable.open(tableURL)) },
    // What each connection asks: the address read from its text, and looked for.
    MicroBenchmark("internal-blocklist-lookup-1m") {
      let host = hosts[position]
      position = (position + 1) & 4_095
      blackHole(AddressKey(host).map { table.contains($0) })
    },
  ]
}

/// The roadmap's goals for some of them: they say pass or fail, not only a number.
let targets: [String: [BenchTarget]] = [
  "micro.internal-blocklist-load-1m": [
    BenchTarget("timePerOperation", .atMost, 2, unit: "s", source: "a million entries load within two seconds, on a phone too")
  ],
  "micro.internal-blocklist-lookup-1m": [
    BenchTarget("timePerOperation", .atMost, 0.000_01, unit: "s", source: "one lookup takes less than a hundredth of a millisecond")
  ],
]

do {
  let options = try Arguments(Array(CommandLine.arguments.dropFirst()), flags: [], options: ["output", "filter", "samples", "commit"])
  let folder = FileManager.default.temporaryDirectory.appending(path: "swirl-internals-\(getpid())", directoryHint: .isDirectory)
  defer { try? FileManager.default.removeItem(at: folder) }
  var benchmarks = try internals() + blocklists(in: folder)
  if let filter = options.value("filter") { benchmarks = benchmarks.filter { $0.name.contains(filter) } }
  var runner = MicroRunner.Options()
  runner.samples = try options.int("samples", default: runner.samples, in: 1...1_000)
  let runs = MicroRunner.run(benchmarks, options: runner) { FileHandle.standardError.write(Data("  \($0)\n".utf8)) }
  var results = BenchResults(
    machine: .current(), build: BuildInfo(commit: options.value("commit") ?? "unknown", configuration: "release, -enable-testing"),
    settings: BenchSettings(size: "full", repetitions: runner.samples, scenarios: ["micro"], clients: ["swirl"], line: "", checkData: ""), runs: runs)
  for index in results.runs.indices {
    results.runs[index].notes.append("Built with -enable-testing, which can cost a little speed.")
    results.runs[index].targets = targets[results.runs[index].scenario]
  }
  if let output = options.value("output") { try results.write(to: URL(filePath: output)) } else { print(Report.markdown(results)) }
} catch {
  FileHandle.standardError.write(Data("\(error)\n".utf8))
  exit(2)
}
#else
import Foundation

FileHandle.standardError.write(
  Data("swirl-internals needs the engine built with -enable-testing and -DSWIRL_INTERNALS. Packages/TorrentKit/Benchmarks/run.sh does that.\n".utf8))
exit(64)
#endif
