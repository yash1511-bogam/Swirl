import Foundation
import Testing
@testable import TorrentEngine

/// Rules choose categories in their order, names follow patterns, and skipping never takes everything.
@Suite("Categories and their rules")
struct CategoryRuleTests {
  static func settings() -> CategorySettings {
    var settings = CategorySettings()
    settings.categories = [
      TransferCategory(id: "films", name: "Films"), TransferCategory(id: "linux", name: "Linux"), TransferCategory(id: "music", name: "Music"),
      TransferCategory(id: "rest", name: "Everything Else"),
    ]
    settings.rules = [
      CategoryRule(id: "r1", category: "linux", conditions: [.tracker("torrent.ubuntu.com"), .tracker("linuxtracker.org")], needsAll: false),
      CategoryRule(id: "r2", category: "films", conditions: [.kind(.video), .size(atLeast: 500_000_000, atMost: nil)]),
      CategoryRule(id: "r3", category: "music", conditions: [.name(TextMatch(.containsAnyWord, "flac, mp3"))]),
    ]
    return settings
  }

  static func film(size: Int64 = 2_000_000_000) -> TransferFacts {
    var kinds = FileKinds()
    kinds.bytes = [.video: size, .document: 2_000]
    return TransferFacts(name: "Big.Buck.Bunny.2008.1080p", trackerHosts: ["https://tracker.example.org/announce"], size: size, kinds: kinds)
  }

  @Test func firstFittingRuleDecides() {
    let settings = Self.settings()
    #expect(settings.decide(Self.film()) == .category("films"))
    let iso = TransferFacts(name: "ubuntu-26.04-desktop-amd64.iso", trackerHosts: ["https://torrent.ubuntu.com/announce"], size: 6_000_000_000)
    #expect(settings.decide(iso) == .category("linux"))
    // A smaller film is no film by this rule, and a name doesn't make it music.
    #expect(settings.decide(Self.film(size: 100_000_000)) == .noCategory)
  }

  @Test func fallbackTakesTheRest() {
    var settings = Self.settings()
    settings.fallback = "rest"
    #expect(settings.decide(Self.film(size: 100_000_000)) == .category("rest"))
    settings.fallback = "gone"
    #expect(settings.tidied.fallback == nil)
  }

  @Test func linksWaitForTheirFiles() {
    let settings = Self.settings()
    // Nothing is known about size or files yet, so the film rule can't tell, and the music rule after it must wait.
    let link = TransferFacts(name: "Some Album [FLAC]", trackerHosts: ["udp://tracker.example.org:1337"])
    #expect(settings.decide(link) == .undecided)
    var known = link
    known.size = 300_000_000
    known.kinds = FileKinds([(name: "01.flac", size: 300_000_000)])
    #expect(settings.decide(known) == .category("music"))
    // A tracker rule decides at once, even for a link.
    let ubuntu = TransferFacts(name: "ubuntu", trackerHosts: ["https://torrent.ubuntu.com:443/announce"])
    #expect(settings.decide(ubuntu) == .category("linux"))
  }

  @Test func disabledRulesAndGoneCategoriesDontCount() {
    var settings = Self.settings()
    settings.rules[1].isEnabled = false
    #expect(settings.decide(Self.film()) == .noCategory)
    settings.rules[1].isEnabled = true
    settings.categories.removeAll { $0.id == "films" }
    #expect(settings.decide(Self.film()) == .noCategory)
    #expect(settings.tidied.rules.map(\.id) == ["r1", "r3"])
  }

  @Test func trackersMatchTheirOwnDomainOnly() {
    let condition = CategoryCondition.tracker("example.org")
    #expect(condition.fits(TransferFacts(name: "a", trackerHosts: ["http://tracker.example.org/announce"])) == true)
    #expect(condition.fits(TransferFacts(name: "a", trackerHosts: ["http://example.org:6969/announce"])) == true)
    #expect(condition.fits(TransferFacts(name: "a", trackerHosts: ["http://notexample.org/announce"])) == false)
    #expect(condition.fits(TransferFacts(name: "a", trackerHosts: ["http://example.org.evil.net/announce"])) == false)
    #expect(CategoryCondition.tracker("  ").fits(TransferFacts(name: "a", trackerHosts: ["http://example.org"])) == false)
  }

  @Test func namesMatchWithoutCaseOrAccents() {
    #expect(TextMatch(.contains, "amelie").fits("Le Fabuleux Destin d'Amélie Poulain"))
    #expect(TextMatch(.startsWith, "the matrix").fits("The.Matrix.1999.2160p"))
    #expect(TextMatch(.endsWith, ".ISO").fits("debian-13.iso"))
    #expect(!TextMatch(.doesNotContain, "cam").fits("Film.CAM.x264"))
    #expect(TextMatch(.equals, "Holiday Album").fits("holiday album"))
    #expect(TextMatch(.wildcard, "*S0?E??*").fits("Show.S02E05.1080p"))
    #expect(!TextMatch(.wildcard, "*S0?E??*").fits("Show.Season.2"))
    #expect(TextMatch(.wildcard, "a*b*c").fits("aXXbYYc"))
    #expect(!TextMatch(.wildcard, "a*b*c").fits("aXXbYY"))
    #expect(TextMatch(.containsAnyWord, "720p 1080p").fits("Film_1080p_WEB"))
  }

  /// A name made to slow down matching still takes no time worth mentioning.
  @Test(.timeLimit(.minutes(1))) func hostileNamesStayFast() {
    let name = String(repeating: "a", count: 100_000) + "b"
    let pattern = String(repeating: "*a", count: 500) + "*c"
    for _ in 0..<20 { #expect(!TextMatch(.wildcard, pattern).fits(name)) }
  }

  @Test func feedsAndFoldersAreSources() {
    let feed = CategoryCondition.feed("F1")
    #expect(feed.fits(TransferFacts(name: "x", source: .feed("F1"))) == true)
    #expect(feed.fits(TransferFacts(name: "x", source: .feed("F2"))) == false)
    #expect(feed.fits(TransferFacts(name: "x")) == false)
    #expect(CategoryCondition.watchedFolder("W").fits(TransferFacts(name: "x", source: .watchedFolder("W"))) == true)
  }

  @Test func kindsAreJudgedBySize() {
    let kinds = FileKinds([(name: "Film.mkv", size: 4_000_000_000), (name: "Film.nfo", size: 4_000), (name: "poster.jpg", size: 900_000)])
    #expect(kinds.main == .video)
    let album = FileKinds([(name: "01.flac", size: 40_000_000), (name: "02.flac", size: 41_000_000), (name: "cover.png", size: 3_000_000)])
    #expect(album.main == .audio)
    #expect(FileKind.of("archive.r07") == .archive)
    #expect(FileKind.of("README") == .other)
    #expect(FileKinds().main == nil)
  }

  @Test func settingsSurviveDamageAndLaterVersions() throws {
    let json = """
      {"version": 7, "categories": [{"id": "a", "name": "A", "colour": "ultraviolet", "place": {"folder": "/x"}}, {"name": "no id"},
       {"id": "b", "name": "B", "priority": 4, "queue": {"maxActiveDownloads": 2, "fromTheFuture": true}}],
       "rules": [{"id": "r", "category": "a", "conditions": [{"type": "name", "match": {"kind": "contains", "text": "x"}}, {"type": "moonPhase", "value": 3}]},
                 {"id": "s", "category": "b", "conditions": [{"type": "tracker", "value": "example.org"}]}],
       "skip": {"skipsSamples": true, "endings": ["nfo"]}, "somethingNew": 1}
      """
    let settings = try JSONDecoder().decode(CategorySettings.self, from: Data(json.utf8))
    #expect(settings.categories.map(\.id) == ["a", "b"])
    #expect(settings.categories[0].colour == .plain)
    #expect(settings.categories[0].place == .folder("/x"))
    #expect(settings.categories[1].priority == .high)
    #expect(settings.categories[1].queue.maxActiveDownloads == 2)
    // A rule with a condition this version doesn't know never fits, rather than fitting too often.
    #expect(settings.rules.first { $0.id == "r" }?.isEnabled == false)
    #expect(settings.rules.first { $0.id == "s" }?.isEnabled == true)
    #expect(settings.skip.skipsSamples)
    let again = try JSONDecoder().decode(CategorySettings.self, from: try JSONEncoder().encode(settings))
    #expect(again == settings)
  }

  @Test func everyPartEncodesAndDecodes() throws {
    var category = TransferCategory(id: "c", name: "Complete")
    category.place = .cloud("ACCOUNT/Films")
    category.unfinishedFolder = "/tmp/unfinished"
    category.downloadLimit = 1_000_000
    category.seeding = SeedingGoals(ratio: 1.5, minutes: nil)
    category.whenGoalReached = .removeWithFiles
    category.priority = .low
    category.skip = FileSkipRules(skipsSamples: true, endings: ["exe"], words: ["trailer"])
    category.naming = "{category}/{name}"
    category.afterwards.unpack = .folder("/tmp/out")
    category.afterwards.copyToCloud = "ACCOUNT/Backup"
    category.afterwards.notifies = true
    category.afterwards.automation = "Sort Films"
    let decoded = try JSONDecoder().decode(TransferCategory.self, from: try JSONEncoder().encode(category))
    #expect(decoded == category)
    let rule = CategoryRule(
      category: "c", conditions: [.size(atLeast: 1, atMost: 2), .kind(.audio), .feed("f"), .watchedFolder("w"), .isPrivate(true), .tracker("t")])
    #expect(try JSONDecoder().decode(CategoryRule.self, from: try JSONEncoder().encode(rule)) == rule)
    let change = TransferChange()
    #expect(try JSONDecoder().decode(TransferChange.self, from: try JSONEncoder().encode(change)) == change)
  }

  // MARK: Naming

  static let date: Date = {
    var calendar = Calendar(identifier: .gregorian)
    calendar.timeZone = TimeZone(identifier: "UTC")!
    return calendar.date(from: DateComponents(year: 2026, month: 3, day: 4, hour: 18, minute: 5))!
  }()

  static var utc: Calendar {
    var calendar = Calendar(identifier: .gregorian)
    calendar.timeZone = TimeZone(identifier: "UTC")!
    return calendar
  }

  @Test func patternsFillInTheirParts() {
    let values = NamePattern.Values(
      name: "Big Buck Bunny", category: "Films", trackerHosts: ["https://tracker.example.org/announce"], finished: Self.date, added: Self.date)
    let rendered = NamePattern("{category}/{year}/{name} ({date} {time}) [{tracker}]").render(values, calendar: Self.utc)
    #expect(rendered?.folders == ["Films", "2026"])
    #expect(rendered?.name == "Big Buck Bunny (2026-03-04 18-05) [example.org]")
  }

  @Test func aSingleFileKeepsItsEnding() {
    let values = NamePattern.Values(name: "Film.2008.mkv", finished: Self.date, isFile: true)
    #expect(NamePattern("{name} ({year})").render(values, calendar: Self.utc)?.name == "Film.2008 (2026).mkv")
    // "Version 2.5" has no ending, only a number.
    let folder = NamePattern.Values(name: "Version 2.5", finished: Self.date, isFile: true)
    #expect(NamePattern("{name}").render(folder, calendar: Self.utc)?.name == "Version 2.5")
  }

  @Test func patternsCantLeadOutside() {
    let values = NamePattern.Values(name: "../../etc/passwd", category: "..", finished: Self.date)
    let rendered = NamePattern("{category}/../{name}").render(values, calendar: Self.utc)
    #expect(rendered != nil)
    for part in (rendered?.folders ?? []) + [rendered?.name ?? ""] {
      #expect(part != ".." && !part.contains("/"))
    }
    #expect(NamePattern("///").render(values) == nil)
    #expect(NamePattern("{nme} {name}").unknownTokens == ["nme"])
  }

  @Test func takenNamesGetANumber() {
    var taken: Set<String> = ["Film", "Film 2", "Clip.mp4"]
    #expect(NamePattern.freeName("Film", isFile: false) { taken.contains($0) } == "Film 3")
    #expect(NamePattern.freeName("Clip.mp4", isFile: true) { taken.contains($0) } == "Clip 2.mp4")
    taken = []
    #expect(NamePattern.freeName("New", isFile: false) { taken.contains($0) } == "New")
  }

  // MARK: Skipping

  static func files(_ list: [(String, Int64)]) -> [FileSkipRules.File] {
    list.enumerated().map { FileSkipRules.File(index: $0.offset, path: $0.element.0.split(separator: "/").map(String.init), size: $0.element.1) }
  }

  @Test func samplesAndEndingsAreLeftOut() {
    let rules = FileSkipRules(skipsSamples: true, endings: [".NFO", "exe"], words: ["trailer"])
    let files = Self.files([
      ("Film/Film.mkv", 4_000_000_000), ("Film/Sample/film-sample.mkv", 40_000_000), ("Film/Film.nfo", 3_000), ("Film/setup.exe", 1_000_000),
      ("Film/Film.Trailer.mp4", 60_000_000), ("Film/Sampler.mkv", 30_000_000),
    ])
    #expect(rules.skipped(files) == [1, 2, 3, 4])
  }

  @Test func nothingIsSkippedThatWouldLeaveNothing() {
    let rules = FileSkipRules(skipsSamples: true, endings: ["mkv"])
    #expect(rules.skipped(Self.files([("a.mkv", 10), ("b.mkv", 20)])).isEmpty)
    // A film called "The Sample" is the torrent, not a preview of it.
    #expect(FileSkipRules(skipsSamples: true).skipped(Self.files([("The Sample (2020).mkv", 3_000_000_000)])).isEmpty)
    #expect(FileSkipRules().skipped(Self.files([("a.nfo", 1)])).isEmpty)
  }
}
