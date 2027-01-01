import Foundation
import FuzzKit

/// Every entrance, from the files of the engine's test folders that are linked beside this one. A new one in a list there
/// is a new target here; a new module needs its file linked (`ln -s ../../../../Tests/<module>Tests/Fuzz/<file> <Area>/`)
/// and a line below.
public enum Registry {
  public static let all: [FuzzTarget] = {
    func parser(_ area: String, _ entrance: CoreFuzz.Parser) -> FuzzTarget {
      FuzzTarget(name: entrance.name, area: area, maxLength: entrance.maxLength, seeds: entrance.seeds, body: .parser(entrance.run))
    }
    func exchange(_ area: String, _ entrance: EngineFuzz.Exchange) -> FuzzTarget {
      FuzzTarget(name: entrance.name, area: area, maxLength: entrance.maxLength, seeds: entrance.seeds, body: .exchange(isolated: entrance.isolated, entrance.run))
    }
    // Cloud storage's only where its files are built (Package.swift).
    #if SWIRL_FUZZ_CLOUD
    let cloudParsers = [("CloudStorage", CloudFuzz.parsers)], cloudExchanges = [("CloudStorage", CloudFuzz.exchanges)]
    #else
    let cloudParsers: [(String, [CoreFuzz.Parser])] = [], cloudExchanges: [(String, [EngineFuzz.Exchange])] = []
    #endif
    let parsers =
      [
        ("TorrentCore", CoreFuzz.parsers), ("TorrentEngine", EngineFuzz.parsers), ("NetworkRoute", RouteFuzz.parsers), ("DownloadKit", DownloadFuzz.parsers),
        ("RemoteKit", RemoteFuzz.parsers),
      ] + cloudParsers
    let exchanges = [("TorrentEngine", EngineFuzz.exchanges), ("NetworkRoute", RouteFuzz.exchanges)] + cloudExchanges
    return parsers.flatMap { area, list in list.map { parser(area, $0) } } + exchanges.flatMap { area, list in list.map { exchange(area, $0) } }
  }()
}
