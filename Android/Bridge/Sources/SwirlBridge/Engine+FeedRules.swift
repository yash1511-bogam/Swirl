import Foundation
import TorrentEngine

/// Feeds' rules with their preview and history, logins, how often feeds are looked at, and moving feeds (OPML) and rules
/// in and out. Docs/MOBILE.md describes every method and the `feedRules` event.
extension Engine {
  static func isFeedRuleMethod(_ name: String) -> Bool {
    ["feed.rule.", "feed.opml.", "feed.login."].contains { name.hasPrefix($0) } || name == "feed.setInterval" || name == "feed.refreshDue"
  }

  /// For the `feedRules` event: the rules, the newest of the history, and what waits for a better quality.
  var feedRulesState: JSON.Object {
    let rules = feeds.rules
    return [
      "rules": rules.rules.map(ruleJSON), "history": JSON.encode(Array(rules.history.prefix(100))), "waiting": JSON.encode(rules.waiting),
    ]
  }

  /// A rule, with how it's been doing.
  func ruleJSON(_ rule: FeedRule) -> JSON.Object {
    var object = JSON.encode(rule) as? JSON.Object ?? [:]
    let stats = feeds.rules.stats[rule.id]
    if let date = stats?.lastMatched { object["lastMatched"] = date.timeIntervalSince1970 }
    object["downloads"] = stats?.downloads ?? 0
    if let problem = feeds.rules.problems[rule.id] { object["problem"] = problem }
    return object
  }

  func feedRulesCall(_ method: String, _ a: Arguments) async throws -> Any? {
    switch method {
    case "feed.rule.list": return ["rules": feeds.rules.rules.map(ruleJSON)]
    case "feed.rule.save":
      let saved = try feeds.saveRule(try JSON.decode(FeedRule.self, a.values["rule"]), applyingNow: a.flag("applyNow"))
      return ruleJSON(saved)
    case "feed.rule.remove": feeds.removeRule(try a.uuid())
    case "feed.rule.setEnabled": feeds.rules.setEnabled(try a.uuid(), a.flag("on", true))
    case "feed.rule.move": feeds.rules.move(try a.uuid(), to: a.integer("to") ?? 0)
    case "feed.rule.preview": return ["entries": JSON.encode(await feeds.preview(try JSON.decode(FeedRule.self, a.values["rule"])))]
    case "feed.rule.checkPattern":
      do {
        _ = try TitlePattern(try a.text("pattern"))
        return [:] as JSON.Object
      } catch let problem as TitlePattern.Problem {
        return ["problem": problem.localizedDescription]
      }
    case "feed.rule.history":
      let rule = try? a.uuid()
      return ["entries": JSON.encode(feeds.rules.history.filter { rule == nil || $0.rule == rule })]
    case "feed.rule.clearHistory": feeds.rules.clearHistory(rule: try? a.uuid())
    case "feed.rule.resetEpisodes": feeds.rules.resetEpisodes(try a.uuid())
    case "feed.rule.export":
      let ids = a.texts("ids").compactMap(UUID.init(uuidString:))
      return ["text": String(decoding: feeds.exportRules(ids.isEmpty ? nil : ids), as: UTF8.self)]
    case "feed.rule.import": return JSON.encode(try feeds.importRules(try importedFile(a)))
    case "feed.opml.export": return ["text": String(decoding: feeds.exportOPML(), as: UTF8.self)]
    case "feed.opml.import": return JSON.encode(try feeds.importOPML(try importedFile(a)))
    case "feed.login.set":
      try await feeds.setLogin(
        try a.uuid(), username: a.optionalText("username") ?? "", password: a.optionalText("password") ?? "", cookie: a.optionalText("cookie") ?? "")
    case "feed.login.remove": try await feeds.removeLogin(try a.uuid())
    case "feed.setInterval": feeds.setInterval(try a.uuid(), a.number("seconds")?.doubleValue)
    case "feed.refreshDue": await feeds.refreshDue()
    default: throw BridgeError.unknownMethod(method)
    }
    return nil
  }

  /// {text} that Kotlin read, or {path} of a copy it made. Files of feeds and rules are small; more is refused.
  private func importedFile(_ a: Arguments) throws -> Data {
    let limit = 8 << 20
    if let text = a.optionalText("text") {
      guard text.utf8.count <= limit else { throw LimitedLoader.Problem.tooLarge }
      return Data(text.utf8)
    }
    return try Self.contents(of: try a.text("path"), limit: limit)
  }
}
