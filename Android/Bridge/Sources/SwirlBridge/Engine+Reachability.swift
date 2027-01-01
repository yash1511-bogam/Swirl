import Foundation
import TorrentEngine

extension Engine {
  /// `reachability.check`: asks the connection check service to connect back ("Check from Outside"). What it finds comes with
  /// every `update`, as `statistics.reachability`.
  func reachabilityCall(_ method: String, _ a: Arguments) async throws -> Any? {
    switch method {
    case "reachability.check":
      store.checkReachability()
      return nil
    default: throw BridgeError.unknownMethod(method)
    }
  }
}

extension JSON {
  /// Whether others can reach this device: the answer, one line for each topic, and the check from outside, with every word
  /// in the person's language.
  static func reachability(_ r: Reachability) -> Object {
    object([
      "verdict": r.verdict.rawValue, "verdictName": r.verdict.name, "summary": r.summary, "outsideIPv4": r.outsideIPv4, "outsideIPv6": r.outsideIPv6,
      "lines": r.lines.map { line in
        object([
          "topic": line.topic.rawValue, "title": line.title, "verdict": line.verdict.rawValue, "verdictName": line.verdict.name, "value": line.value,
          "reason": line.reason, "nextStep": line.nextStep,
        ])
      },
      "check": connectionCheck(r.check),
    ])
  }

  static func connectionCheck(_ c: ConnectionCheckStatus) -> Object {
    object([
      "isAvailable": c.isAvailable, "isRunning": c.isRunning, "canRun": c.canRun, "unavailableReason": c.unavailableReason, "problem": c.problem,
      "finishedAt": c.finishedAt?.timeIntervalSince1970, "nextAllowed": c.nextAllowed?.timeIntervalSince1970,
      "results": c.results.map { result in
        object([
          "family": result.family.rawValue, "address": result.address, "tcp": result.tcp.rawValue, "utp": result.utp.rawValue, "dht": result.dht.rawValue,
          "problem": result.problem, "date": result.date.timeIntervalSince1970,
        ])
      },
    ])
  }
}
