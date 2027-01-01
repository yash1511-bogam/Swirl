import Foundation
import Testing
@testable import TorrentEngine

/// Feed rules: their conditions, patterns that can't hang anything, series that take each episode once, and their files.
@Suite("Feed rules", .timeLimit(.minutes(1)))
struct FeedRuleTests {
  static let now = Date(timeIntervalSince1970: 1_742_040_000)
  static let feed = UUID()

  static func item(
    _ title: String, feed: UUID = FeedRuleTests.feed, size: Int64? = nil, seeds: Int? = nil, categories: [String] = [], age: TimeInterval = 0,
    isDownloaded: Bool = false
  ) -> FeedCandidate {
    let date = now.addingTimeInterval(-age)
    return FeedCandidate(
      feed: feed, item: title, title: title, size: size, seeds: seeds, categories: categories, published: date, firstSeen: date,
      torrentURL: "https://example.org/" + (title.addingPercentEncoding(withAllowedCharacters: .alphanumerics) ?? "") + ".torrent", isDownloaded: isDownloaded)
  }

  static func engine(_ rules: [FeedRule], ledger: SeriesLedger = SeriesLedger()) -> FeedRuleEngine { FeedRuleEngine(rules: rules, ledger: ledger, now: now) }

  static func severance(_ options: SeriesOptions = SeriesOptions(title: "Severance")) -> FeedRule { FeedRule(name: "Severance", series: options) }

  // MARK: Conditions

  @Test func wordsChooseWhatIsDownloaded() {
    let rule = FeedRule(name: "Ubuntu", conditions: [.containsAll("ubuntu lts"), .containsNone("beta, \"daily build\"")])
    var engine = Self.engine([rule])
    let chosen = engine.decide([
      Self.item("Ubuntu 24.04 LTS Desktop"), Self.item("Ubuntu 24.10 Desktop"), Self.item("Ubuntu 26.04 LTS Beta"), Self.item("ubuntu_26.04_lts_daily_build"),
    ])
    #expect(chosen.map(\.candidate.title) == ["Ubuntu 24.04 LTS Desktop"])
    #expect(chosen.first?.rule == rule.id)
    #expect(chosen.first?.keys == [])
  }

  @Test func wordsIgnoreAccentsCapitalsAndWideForms() {
    var engine = Self.engine([FeedRule(name: "4K", conditions: [.containsAny("2160p, 4k")])])
    let chosen = engine.decide([Self.item("Amélie 2001 2160p"), Self.item("Amelie 2001 1080p"), Self.item("ＦＩＬＭ ４Ｋ")])
    #expect(Set(chosen.map(\.candidate.title)) == ["Amélie 2001 2160p", "ＦＩＬＭ ４Ｋ"])
  }

  @Test func sizesSeedsAgeAndCategories() {
    let rule = FeedRule(name: "Films", conditions: [.size(atLeast: 1_000_000_000, atMost: 10_000_000_000), .seeds(atLeast: 5), .age(atMost: 86_400), .category("movies")])
    var engine = Self.engine([rule])
    let chosen = engine.decide([
      Self.item("Fits", size: 2_000_000_000, seeds: 10, categories: ["Movies/HD"], age: 3_600),
      Self.item("No size", seeds: 10, categories: ["Movies"]),
      Self.item("Too small", size: 700_000_000, seeds: 10, categories: ["Movies"]),
      Self.item("Too few seeds", size: 2_000_000_000, seeds: 2, categories: ["Movies"]),
      Self.item("Too old", size: 2_000_000_000, seeds: 10, categories: ["Movies"], age: 2 * 86_400),
      Self.item("Other category", size: 2_000_000_000, seeds: 10, categories: ["TV"]),
      Self.item("No category", size: 2_000_000_000, seeds: 10),
    ])
    #expect(chosen.map(\.candidate.title) == ["Fits"])
  }

  /// The first rule that fits decides, rules only read their own feeds, and switched off ones read nothing.
  @Test func theFirstRuleThatFitsDecides() {
    let tv = UUID(), films = UUID()
    let first = FeedRule(name: "Everything in 4K", conditions: [.containsAll("2160p")])
    let second = FeedRule(name: "TV", feeds: [tv], conditions: [.containsAll("s01")])
    let off = FeedRule(name: "Off", isEnabled: false, conditions: [.containsAll("show")])
    var engine = Self.engine([first, second, off])
    let chosen = engine.decide([Self.item("Show S01E01 2160p", feed: tv), Self.item("Show S01E02 1080p", feed: tv), Self.item("Show S01E03 1080p", feed: films)])
    #expect(Dictionary(uniqueKeysWithValues: chosen.map { ($0.candidate.title, $0.rule) }) == ["Show S01E01 2160p": first.id, "Show S01E02 1080p": second.id])
  }

  @Test func itemsThatWereDownloadedAreLeftAlone() {
    var engine = Self.engine([FeedRule(name: "All", conditions: [.containsAll("show")])])
    #expect(engine.decide([Self.item("Show S01E01", isDownloaded: true)]).isEmpty)
  }

  // MARK: Patterns

  @Test func patternsDecideToo() {
    let rule = FeedRule(name: "Pattern", conditions: [.matches("s\\d{2}e\\d{2}"), .doesNotMatch("\\b(cam|ts)\\b")])
    var engine = Self.engine([rule])
    let chosen = engine.decide([Self.item("Show S01E02 1080p"), Self.item("Show S01E03 TS"), Self.item("Show 1x04")])
    #expect(chosen.map(\.candidate.title) == ["Show S01E02 1080p"])
    #expect(engine.problems.isEmpty)
  }

  /// However a pattern is made, it can't hold up a look at a feed: it's stopped, counts as not fitting, and the rule says why.
  @Test func aPatternThatTakesTooLongIsStopped() {
    let rule = FeedRule(name: "Hostile", conditions: [.matches("(x+x+)+y")])
    var engine = Self.engine([rule])
    engine.titleBudget = 1_000
    #expect(engine.decide([Self.item(String(repeating: "x", count: 2_000) + "y")]).isEmpty)
    #expect(engine.problems[rule.id] != nil)
  }

  @Test func aDeadlineThatHasPassedStopsEveryPattern() {
    let rule = FeedRule(name: "Pattern", conditions: [.matches("s\\d{2}e\\d{2}")])
    var engine = Self.engine([rule])
    engine.deadline = ContinuousClock.now - .seconds(1)
    #expect(engine.decide([Self.item("Show S01E02 1080p")]).isEmpty)
    #expect(engine.problems[rule.id] != nil)
  }

  /// Patterns on which engines that go back take longer with every character, until they never end.
  @Test(arguments: ["(a+)+$", "(a|aa)+$", "(a*)*b", "^(a|a?)+$", "(.*a){12}x"])
  func patternsThatHangOtherEnginesFinish(_ source: String) throws {
    let pattern = try TitlePattern(source)
    var budget = TitlePattern.defaultBudget
    #expect(pattern.evaluate(PatternSubject(String(repeating: "a", count: 2_000) + "!"), budget: &budget) == .noMatch)
    // The work grows with the length of the title, so it's far from the budget.
    #expect(budget > TitlePattern.defaultBudget / 2)
  }

  @Test func aBudgetStopsAPattern() throws {
    let pattern = try TitlePattern("(a|b)*c")
    let subject = PatternSubject(String(repeating: "ab", count: 1_000))
    var budget = 500
    #expect(pattern.evaluate(subject, budget: &budget) == .stopped)
    #expect(budget == 0)
    var spent = 0
    #expect(pattern.evaluate(subject, budget: &spent) == .stopped)
    var plenty = TitlePattern.defaultBudget
    #expect(pattern.evaluate(subject, budget: &plenty, deadline: ContinuousClock.now - .seconds(1)) == .stopped)
  }

  @Test func cancellingTheTaskStopsAPattern() async throws {
    let pattern = try TitlePattern("(a|b)*c")
    let outcome = await Task {
      withUnsafeCurrentTask { $0?.cancel() }
      var budget = TitlePattern.defaultBudget
      return pattern.evaluate(PatternSubject(String(repeating: "ab", count: 1_000)), budget: &budget)
    }.value
    #expect(outcome == .stopped)
  }

  @Test(arguments: [
    ("s\\d{2}e\\d{2}", "Show.S01E02.720p", true),
    ("(?-i)S\\d+E\\d+", "show.s01e02", false),
    ("^the", "The Bear S01E01", true),
    ("^bear", "The Bear S01E01", false),
    ("1080p$", "Show 1080p", true),
    ("\\bweb\\b", "Show 1080p WEB h264", true),
    ("\\bweb\\b", "Webster S01E01", false),
    ("(1080|2160)p", "Show 720p", false),
    ("colou?r", "Colour", true),
    ("a{3}", "baaab", true),
    ("a{3}", "baab", false),
    ("a{,2}b", "b", true),
    ("[^a-z]x264", "show.x264", true),
    ("\\Qa.b\\E", "xaxb", false),
    ("\\Qa.b\\E", "xa.b", true),
    ("сезон \\d+", "Северное сияние Сезон 1", true),
    ("第\\d+話", "葬送のフリーレン 第28話", true),
    ("épisode \\d", "ÉPISODE 3", true),
    ("x*", "", true),
    ("(?i)HEVC|x265", "show.x265", true),
    ("(?<name>s\\d+)e\\d+", "show s01e01", true),
    ("a|", "anything", true),
  ])
  func patternsMatchAsWritten(_ source: String, _ title: String, _ expected: Bool) throws {
    #expect(try TitlePattern(source).matches(title) == expected)
  }

  @Test func patternsThatNeedGoingBackAreRefused() {
    #expect(throws: TitlePattern.Problem.backReference) { try TitlePattern("(a)\\1") }
    #expect(throws: TitlePattern.Problem.backReference) { try TitlePattern("(?<name>a)\\k<name>") }
    #expect(throws: TitlePattern.Problem.backReference) { try TitlePattern("(?P=name)") }
    #expect(throws: TitlePattern.Problem.lookaround) { try TitlePattern("(?=a)b") }
    #expect(throws: TitlePattern.Problem.lookaround) { try TitlePattern("(?!a)b") }
    #expect(throws: TitlePattern.Problem.lookaround) { try TitlePattern("(?<=a)b") }
    #expect(throws: TitlePattern.Problem.lookaround) { try TitlePattern("(?<!a)b") }
    #expect(throws: TitlePattern.Problem.notSupported("++")) { try TitlePattern("a++") }
    #expect(throws: TitlePattern.Problem.notSupported("\\p")) { try TitlePattern("\\p{L}") }
  }

  @Test func brokenPatternsSayWhere() {
    #expect(throws: TitlePattern.Problem.empty) { try TitlePattern("") }
    #expect(throws: TitlePattern.Problem.tooLong) { try TitlePattern(String(repeating: "a", count: 1_001)) }
    #expect(throws: TitlePattern.Problem.tooComplex) { try TitlePattern("a{2,1}") }
    #expect(throws: TitlePattern.Problem.tooComplex) { try TitlePattern("((a{1000}){1000}){1000}") }
    // Nothing repeated a great many times adds no states, and is refused all the same, at once.
    #expect(throws: TitlePattern.Problem.tooComplex) { try TitlePattern("(?:(?:(?:(?:){1000}){1000}){1000}){1000}") }
    #expect(throws: TitlePattern.Problem.invalid(at: 4)) { try TitlePattern("[abc") }
    #expect(throws: TitlePattern.Problem.invalid(at: 4)) { try TitlePattern("(abc") }
    #expect(throws: TitlePattern.Problem.invalid(at: 4)) { try TitlePattern("abc)") }
    #expect(throws: TitlePattern.Problem.invalid(at: 1)) { try TitlePattern("*abc") }
    #expect(FeedRule(name: "", conditions: [.matches("(a")]).problems.count == 1)
  }

  // MARK: Series

  @Test func anEpisodeIsNeverDownloadedTwice() {
    let rule = Self.severance()
    var engine = Self.engine([rule])
    let other = UUID()
    let first = engine.decide([Self.item("Severance.S02E05.1080p.WEB.h264-NTb", age: 200), Self.item("Severance S02E05 720p HDTV x264-SYNCOPY", feed: other, age: 100)])
    #expect(first.count == 1)
    #expect(first.first?.keys == ["severance|S2E5"])
    #expect(first.first?.episode == "S02E05")
    // Later looks at any feed, with what was noted.
    for title in ["Severance.S02E05.2160p.WEB.h265-FLUX", "Severance S02E05 1080p", "[Group] Severance - S02E05 [1080p]"] {
      var next = FeedRuleEngine(rules: [rule], ledger: engine.ledger, now: Self.now.addingTimeInterval(3_600))
      #expect(next.decide([Self.item(title, feed: other)]).isEmpty, "\(title)")
    }
    // Once it's added, it stays taken for good.
    engine.ledger.confirm(first[0].keys, rule: rule.id, title: first[0].candidate.title)
    engine.now = Self.now.addingTimeInterval(30 * 86_400)
    #expect(engine.expire().isEmpty)
    #expect(engine.decide([Self.item("Severance.S02E05.720p.WEB.h264-OTHER")]).isEmpty)
    #expect(engine.decide([Self.item("Severance.S02E06.720p.WEB.h264-OTHER")]).count == 1)
  }

  @Test func anEpisodeThatCouldNotBeAddedCanComeAgain() {
    let rule = Self.severance()
    var engine = Self.engine([rule])
    let first = engine.decide([Self.item("Severance.S02E05.1080p.WEB.h264-NTb")])
    engine.ledger.release(first[0].keys, rule: rule.id)
    #expect(engine.decide([Self.item("Severance.S02E05.720p.WEB.h264-OTHER")]).count == 1)
  }

  /// A claim that was never confirmed, because the app ended before it knew, is given back after two days.
  @Test func claimsThatWereNeverConfirmedExpire() {
    var engine = Self.engine([Self.severance()])
    #expect(engine.decide([Self.item("Severance.S02E05.1080p.WEB.h264-NTb")]).count == 1)
    engine.now = Self.now.addingTimeInterval(2 * 86_400 + 60)
    _ = engine.expire()
    #expect(engine.decide([Self.item("Severance.S02E05.720p.WEB.h264-OTHER")]).count == 1)
  }

  @Test func aCorrectionReplacesAnEpisodeOnce() {
    let rule = Self.severance()
    var engine = Self.engine([rule])
    let first = engine.decide([Self.item("Severance.S02E05.1080p.WEB.h264-NTb")])
    engine.ledger.confirm(first[0].keys, rule: rule.id, title: first[0].candidate.title)
    #expect(engine.decide([Self.item("Severance.S02E05.PROPER.720p.WEB.h264-NTb")]).isEmpty)
    #expect(engine.decide([Self.item("Severance.S02E05.PROPER.1080p.WEB.h264-NTb")]).map(\.isCorrection) == [true])
    #expect(engine.decide([Self.item("Severance.S02E05.PROPER.1080p.WEB.h264-OTHER")]).isEmpty)
    #expect(engine.decide([Self.item("Severance.S02E05.REPACK.2160p.WEB.h265-FLUX")]).isEmpty)

    let strict = Self.severance(SeriesOptions(title: "Severance", takesCorrections: false))
    var strictEngine = Self.engine([strict])
    let taken = strictEngine.decide([Self.item("Severance.S02E05.1080p.WEB.h264-NTb")])
    strictEngine.ledger.confirm(taken[0].keys, rule: strict.id, title: taken[0].candidate.title)
    #expect(strictEngine.decide([Self.item("Severance.S02E05.PROPER.1080p.WEB.h264-NTb")]).isEmpty)
  }

  @Test func aSeriesBeginsWhereItIsToldTo() {
    var engine = Self.engine([Self.severance(SeriesOptions(title: "Severance", start: .episode(season: 2, episode: 3)))])
    let chosen = engine.decide(["Severance S01E09 1080p", "Severance S02E02 1080p", "Severance S02E03 1080p", "Severance S03E01 1080p"].map { Self.item($0) })
    #expect(Set(chosen.compactMap(\.episode)) == Set(["S02E03", "S03E01"]))
  }

  @Test func wholeSeasonsOnlyWhenTheRuleTakesThem() {
    var engine = Self.engine([Self.severance()])
    #expect(engine.decide([Self.item("Severance S02 1080p WEB-DL")]).isEmpty)
    var packing = Self.engine([Self.severance(SeriesOptions(title: "Severance", takesSeasonPacks: true))])
    #expect(packing.decide([Self.item("Severance S02 1080p WEB-DL")]).count == 1)
    // Its episodes came with it.
    #expect(packing.decide([Self.item("Severance S02E05 1080p WEB-DL")]).isEmpty)
    #expect(packing.decide([Self.item("Severance S03E01 1080p WEB-DL")]).count == 1)
  }

  @Test func aRuleWaitsForTheQualityItPrefers() {
    var engine = Self.engine([Self.severance(SeriesOptions(title: "Severance", quality: QualityPreference(resolution: 1080), wait: 3_600))])
    #expect(engine.decide([Self.item("Severance S02E05 480p HDTV x264")]).isEmpty)
    #expect(engine.nextDeadline == Self.now.addingTimeInterval(3_600))
    engine.now = Self.now.addingTimeInterval(600)
    #expect(engine.decide([Self.item("Severance S02E05 1080p WEB h264")]).map(\.candidate.title) == ["Severance S02E05 1080p WEB h264"])
    #expect(engine.nextDeadline == nil)
    #expect(engine.decide([Self.item("Severance S02E05 2160p WEB h265")]).isEmpty)
  }

  @Test func afterWaitingTheBestThatCameIsTaken() {
    var engine = Self.engine([Self.severance(SeriesOptions(title: "Severance", quality: QualityPreference(resolution: 1080), wait: 3_600))])
    #expect(engine.decide([Self.item("Severance S02E05 480p HDTV x264")]).isEmpty)
    engine.now = Self.now.addingTimeInterval(1_200)
    #expect(engine.decide([Self.item("Severance S02E05 720p HDTV x264")]).isEmpty)
    #expect(engine.expire().isEmpty)
    engine.now = Self.now.addingTimeInterval(3_601)
    #expect(engine.expire().map(\.candidate.title) == ["Severance S02E05 720p HDTV x264"])
    #expect(engine.decide([Self.item("Severance S02E05 1080p WEB h264")]).isEmpty)
  }

  @Test func copiesFromTheCinemaAreLeftOut() {
    var engine = Self.engine([Self.severance()])
    #expect(engine.decide([Self.item("Severance S02E05 HDCAM x264")]).isEmpty)
    #expect(engine.decide([Self.item("Severance S02E05 1080p WEB h264")]).count == 1)
  }

  @Test func whatThePersonDownloadedCountsAsTaken() {
    var engine = Self.engine([Self.severance()])
    engine.noteTaken(Self.item("Severance S02E06 720p HDTV"))
    #expect(engine.decide([Self.item("Severance.S02E06.1080p.WEB.h264-NTb")]).isEmpty)
    #expect(engine.decide([Self.item("Severance.S02E07.1080p.WEB.h264-NTb")]).count == 1)
  }

  /// Without a series' name, each series the conditions let through is followed by the name its titles give.
  @Test func aRuleWithoutASeriesNameKeepsSeriesApart() {
    var engine = Self.engine([FeedRule(name: "TV", conditions: [.containsAll("1080p")], series: SeriesOptions())])
    let chosen = engine.decide([
      Self.item("Severance S02E05 1080p", age: 300), Self.item("Silo S02E05 1080p", age: 200), Self.item("Severance.S02E05.1080p.WEB-OTHER", age: 100),
    ])
    #expect(Set(chosen.map(\.candidate.title)) == ["Severance S02E05 1080p", "Silo S02E05 1080p"])
  }

  @Test func thePreviewSaysWhatARuleWouldDoAndWhy() {
    let earlier = FeedRule(name: "Everything in 4K", conditions: [.containsAll("2160p")])
    let rule = Self.severance()
    var engine = Self.engine([earlier, rule])
    let verdicts = engine.preview(rule, [
      Self.item("Severance S02E05 1080p WEB h264", age: 300), Self.item("Severance S02E05 2160p WEB h265", age: 200), Self.item("Silo S02E05 1080p", age: 100),
      Self.item("Severance S02E04 1080p", age: 400, isDownloaded: true),
    ])
    #expect(verdicts.map(\.decision) == [.download, .otherRule, .noMatch, .downloaded])
    #expect(verdicts[0].episode == "S02E05")
    #expect(verdicts[0].quality == "1080p WEB-DL H.264")
    #expect(verdicts[0].reasons.contains { $0.kind == .episode && $0.fits })
    #expect(verdicts[1].otherRule == earlier.id)
    // A preview changes nothing that's kept.
    var fresh = Self.engine([earlier, rule])
    #expect(fresh.decide([Self.item("Severance S02E05 1080p WEB h264")]).count == 1)
  }

  @Test func theLedgerForgetsRulesThatAreGone() {
    let kept = Self.severance(), gone = FeedRule(name: "Silo", series: SeriesOptions(title: "Silo"))
    var engine = Self.engine([kept, gone])
    _ = engine.decide([Self.item("Severance S02E05 1080p"), Self.item("Silo S02E05 1080p")])
    var ledger = engine.ledger
    ledger.keep(only: [kept.id])
    #expect(ledger.taken.keys.sorted() == [kept.id.uuidString])
    let again = try? JSONDecoder().decode(SeriesLedger.self, from: JSONEncoder().encode(ledger))
    #expect(again == ledger)
  }

  // MARK: Saving and files

  @Test func rulesKeepEverythingWhenSaved() throws {
    let rule = FeedRule(
      name: "All", feeds: [UUID()],
      conditions: [
        .containsAll("a b"), .containsAny("c"), .containsNone("d"), .matches("e+"), .doesNotMatch("f"), .size(atLeast: 1, atMost: nil), .age(atMost: 86_400),
        .category("TV"), .seeds(atLeast: 3),
      ],
      series: SeriesOptions(
        title: "Show", start: .date(year: 2024, month: 3, day: 1), quality: QualityPreference(resolution: 1080, source: .web, codec: .hevc), wait: 3_600,
        takesCorrections: false, takesSeasonPacks: true),
      action: FeedAction(
        category: "tv", place: .cloud(account: UUID(), path: "TV/Shows"), startsPaused: true, priority: .low, downloadLimit: 1_000, uploadLimit: 2_000,
        labels: ["x"]))
    #expect(try JSONDecoder().decode(FeedRule.self, from: JSONEncoder().encode(rule)) == rule)
  }

  /// What a later version adds is left out, and a rule with a condition this version doesn't know doesn't download anything.
  @Test func rulesFromALaterVersionAreReadCarefully() throws {
    let text = """
      {"id":"6F1C1F4E-6D0B-4C59-9A3C-2B1D8C1A0E11","name":"Later","isEnabled":true,"feeds":["not an ID","6F1C1F4E-6D0B-4C59-9A3C-2B1D8C1A0E12"],
       "conditions":[{"type":"containsAll","text":"a"},{"type":"fromTheFuture","x":1}],
       "action":{"priority":4,"downloadLimit":-5,"place":{"folder":""}},"newField":true}
      """
    let rule = try JSONDecoder().decode(FeedRule.self, from: Data(text.utf8))
    #expect(rule.conditions == [.containsAll("a")])
    #expect(!rule.isEnabled)
    #expect(rule.feeds == [UUID(uuidString: "6F1C1F4E-6D0B-4C59-9A3C-2B1D8C1A0E12")!])
    #expect(rule.action.priority == .high)
    #expect(rule.action.downloadLimit == nil)
    #expect(rule.action.place == nil)
  }

  @Test func ruleFilesMoveRulesBetweenDevices() throws {
    let rule = FeedRule(name: "Linux", feeds: [UUID()], conditions: [.containsAll("ubuntu")], series: SeriesOptions(title: "Ubuntu"))
    let data = FeedRuleFile(rules: [FeedRuleFile.Entry(rule: rule, feeds: ["https://example.org/linux.xml"])]).data()
    let read = try FeedRuleFile.read(data)
    #expect(read.map(\.rule) == [rule.tidied])
    #expect(read.first?.feeds == ["https://example.org/linux.xml"])
  }

  @Test func readsTheRulesQBittorrentExports() throws {
    let text = #"""
      {
        "Severance": {"enabled": true, "mustContain": "Severance 1080p", "mustNotContain": "HDCAM|TS", "useRegex": false, "episodeFilter": "2x05-;",
          "smartFilter": true, "affectedFeeds": ["https://example.org/tv.xml"], "assignedCategory": "TV", "savePath": "/Volumes/Media/TV",
          "addPaused": false, "torrentParams": {"tags": ["tv"]}},
        "Anime": {"enabled": false, "mustContain": "Frieren|Dungeon Meshi", "useRegex": false, "affectedFeeds": []},
        "Pattern": {"mustContain": "^Show\\.S\\d+", "useRegex": true}
      }
      """#
    let read = try FeedRuleFile.read(Data(text.utf8))
    #expect(read.map(\.rule.name) == ["Anime", "Pattern", "Severance"])
    let anime = read[0], pattern = read[1], severance = read[2]
    #expect(anime.rule.conditions == [.matches("(?:Frieren)|(?:Dungeon.*Meshi)")])
    #expect(!anime.rule.isEnabled)
    #expect(pattern.rule.conditions == [.matches("^Show\\.S\\d+")])
    #expect(severance.rule.conditions == [.containsAll("Severance 1080p"), .containsNone("HDCAM, TS")])
    #expect(severance.rule.series?.start == .episode(season: 2, episode: 5))
    #expect(severance.rule.action.labels == ["tv"])
    #expect(severance.categoryName == "TV")
    #expect(severance.folder == "/Volumes/Media/TV")
    #expect(severance.feeds == ["https://example.org/tv.xml"])
    // What qBittorrent's words mean is what Swirl's do.
    var engine = Self.engine(read.map(\.rule))
    #expect(engine.decide([Self.item("Severance.S02E05.1080p.WEB.h264-NTb"), Self.item("Severance S02E05 1080p HDCAM")]).count == 1)
  }

  @Test(arguments: ["[1,2,3]", "{}", "{\"x\": 5}", "{\"kind\":\"other\",\"version\":1,\"rules\":[]}", "\u{FF}\u{FE}", ""])
  func damagedRuleFilesAreRefused(_ text: String) {
    #expect(throws: FeedRuleFile.Problem.unreadable) { try FeedRuleFile.read(Data(text.utf8)) }
  }

  @Test func wordsAreReadTheWayPeopleWriteThem() {
    #expect(FeedWords.parse("Ubuntu, \"long term\";LTS") == ["ubuntu", "long term", "lts"])
    #expect(FeedWords.normalize("Amélie.2001_ＦＨＤ") == "amelie 2001 fhd")
    #expect(FeedRule(name: "", series: SeriesOptions(title: "Severance")).suggestedName == "Severance")
    #expect(FeedRule(name: "", conditions: [.containsAll("ubuntu lts")]).suggestedName == "ubuntu lts")
  }
}
