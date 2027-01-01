import Foundation
import FuzzKit

/// Every entrance of Swirl Server's own, from the files of its test folders that are linked beside this one. A new one in a
/// list there is a new target here; a new test folder needs its file linked (`ln -s ../../../../Tests/<module>Tests/Fuzz/<file>
/// <Area>/`) and a line below. They all have the area "SwirlServer", which fuzz.yml fuzzes as one.
public enum ServerRegistry {
  public static let all: [FuzzTarget] = {
    let area = "SwirlServer"
    func parser(_ entrance: (name: String, maxLength: Int, seeds: @Sendable () -> [Data], run: @Sendable (Data) throws -> Void)) -> FuzzTarget {
      FuzzTarget(name: entrance.name, area: area, maxLength: entrance.maxLength, seeds: entrance.seeds, body: .parser(entrance.run))
    }
    func exchange(_ entrance: CompatibilityFuzz.Exchange) -> FuzzTarget {
      FuzzTarget(name: entrance.name, area: area, maxLength: entrance.maxLength, seeds: entrance.seeds, body: .exchange(isolated: entrance.isolated, entrance.run))
    }
    let parsers = ServerCoreFuzz.parsers.map(parser) + ServerWebFuzz.parsers.map(parser) + CompatibilityFuzz.parsers.map(parser)
    return parsers + CompatibilityFuzz.exchanges.map(exchange)
  }()
}
