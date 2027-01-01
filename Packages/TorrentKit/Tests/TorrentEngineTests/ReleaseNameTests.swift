import Foundation
import Testing
@testable import TorrentEngine

/// Release names the way scene groups, fansubs and sites in many languages write them: the series, the episode, and the
/// quality, which series rules decide by.
@Suite("Release names")
struct ReleaseNameTests {
  /// What a title says. `episode` is `ReleaseName.summary`, "" for none.
  struct Expected: Sendable {
    var title: String
    var show: String
    var episode: String
    var resolution: Int?
    var source: ReleaseSource?
    var codec: ReleaseCodec?
    var version = 0
    var isHDR = false

    init(
      _ title: String, _ show: String, _ episode: String, _ resolution: Int? = nil, _ source: ReleaseSource? = nil, _ codec: ReleaseCodec? = nil,
      version: Int = 0, hdr: Bool = false
    ) {
      self.title = title
      self.show = show
      self.episode = episode
      self.resolution = resolution
      self.source = source
      self.codec = codec
      self.version = version
      isHDR = hdr
    }
  }

  static func check(_ expected: Expected) {
    let release = ReleaseName(expected.title)
    let title = expected.title
    #expect(release.belongs(to: expected.show), "\(title): the series came out as “\(release.show)”")
    #expect(release.summary == expected.episode, "\(title)")
    #expect(release.resolution == expected.resolution, "\(title)")
    #expect(release.source == expected.source, "\(title)")
    #expect(release.codec == expected.codec, "\(title)")
    #expect(release.version == expected.version, "\(title)")
    #expect(release.isHDR == expected.isHDR, "\(title)")
  }

  static let shows = [
    "Slow Horses", "The Bear", "Severance", "Andor", "Shogun", "Fallout", "The Gentlemen", "Bad Sisters", "Silo", "Foundation", "Reacher", "The Boys",
    "Industry", "Arcane", "Hijack", "Lupin", "Babylon Berlin", "Squid Game", "Alice in Borderland", "Money Heist", "Tokyo Vice", "True Detective",
    "Peaky Blinders", "Gomorra", "Dark Matter",
  ]

  /// Every series in each of the ways its releases are named, with seasons and episodes that differ from one to the next.
  static var everyWay: [Expected] {
    var all: [Expected] = []
    for (index, name) in shows.enumerated() {
      let s = index % 4 + 1, e = index * 7 % 23 + 1
      let ss = "0\(s)", ee = e < 10 ? "0\(e)" : "\(e)", many = max(e, 2)
      let dotted = name.replacingOccurrences(of: " ", with: ".")
      all += [
        Expected("\(dotted).S\(ss)E\(ee).1080p.WEB.h264-NTb", name, "S\(s)E\(e)", 1080, .web, .avc),
        Expected("\(name) S\(ss)E\(ee) 720p HDTV x264-SYNCOPY", name, "S\(s)E\(e)", 720, .tv, .avc),
        Expected("\(dotted).S\(ss)E\(ee).2160p.AMZN.WEB-DL.DDP5.1.HDR.H.265-FLUX", name, "S\(s)E\(e)", 2160, .web, .hevc, hdr: true),
        Expected("\(name) - \(s)x\(ee) - The Long Night [HDTV 720p]", name, "S\(s)E\(e)", 720, .tv),
        Expected("[SubsPlease] \(name) - \(ee) (1080p) [8F3B6D1A].mkv", name, "E\(e)", 1080),
        Expected("[Erai-raws] \(name) - \(ee)v2 [1080p][Multiple Subtitle][8F3B6D1A].mkv", name, "E\(e)", 1080, version: 1),
        Expected("\(dotted).S\(ss)E\(ee).German.DL.1080p.WEB.x264-WvF", name, "S\(s)E\(e)", 1080, .web, .avc),
        Expected("\(name) - Staffel \(s) Folge \(e) (German) 720p WEB", name, "S\(s)E\(e)", 720, .web),
        Expected("\(name) Saison \(s) Épisode \(e) VOSTFR 1080p WEB-DL", name, "S\(s)E\(e)", 1080, .web),
        Expected("\(name) [HDTV 720p][Cap.\(s)\(ee)][Español Castellano]", name, "S\(s)E\(e)", 720, .tv),
        Expected("\(name) / Сезон: \(s) / Серии: 1-\(many) из 24 [2024, WEB-DL 1080p]", name, "S\(s)E1-\(many)", 1080, .web),
        Expected("[桜都字幕组] \(name) 第\(s)季 第\(ee)集 [1080p][简体内嵌]", name, "S\(s)E\(e)", 1080),
        Expected("\(dotted).S\(ss)E\(ee).PROPER.720p.WEB.h264-GROUP", name, "S\(s)E\(e)", 720, .web, .avc, version: 1),
        Expected("\(dotted).S\(ss)E\(ee).REPACK.1080p.AMZN.WEBRip.DDP5.1.x264-NTb", name, "S\(s)E\(e)", 1080, .webrip, .avc, version: 1),
      ]
    }
    return all
  }

  /// Titles as they come, each with something that's easy to get wrong.
  static let hard: [Expected] = [
    Expected("The.Expanse.S03E01.1080p.WEB.h264-GROUP", "The Expanse", "S3E1", 1080, .web, .avc),
    Expected("Doctor.Who.2005.S13E01.720p.HDTV.x264-SHIELD", "Doctor Who", "S13E1", 720, .tv, .avc),
    Expected("Law.and.Order.SVU.S25E05.1080p.WEB.h264-GROUP", "Law & Order SVU", "S25E5", 1080, .web, .avc),
    Expected("Charlotte's Web 2006 1080p BluRay x264", "Charlotte's Web", "", 1080, .bluray, .avc),
    Expected("Spider-Man Across the Spider-Verse 2023 2160p WEB-DL DDP5.1 Atmos DV HDR H.265-FLUX", "Spider-Man Across the Spider-Verse", "", 2160, .web, .hevc, hdr: true),
    Expected("(500) Days of Summer 2009 720p BluRay x264", "(500) Days of Summer", "", 720, .bluray, .avc),
    Expected("[SubsPlease] Sousou no Frieren - 28 (1080p) [A1B2C3D4].mkv", "Sousou no Frieren", "E28", 1080),
    Expected("[Erai-raws] Dungeon Meshi - 12 [1080p][Multiple Subtitle][ENG][POR-BR][SPA-LA][SPA][ARA][FRE][GER][ITA][RUS].mkv", "Dungeon Meshi", "E12", 1080),
    Expected("[Judas] Shingeki no Kyojin - S04E28 [1080p][HEVC x265 10bit][Multi-Subs]", "Shingeki no Kyojin", "S4E28", 1080, nil, .hevc),
    Expected("[HorribleSubs] One Punch Man S2 - 05 [720p].mkv", "One Punch Man", "S2E5", 720),
    Expected("Breaking Bad S01-S05 Complete 1080p BluRay x265 HEVC", "Breaking Bad", "S1-5", 1080, .bluray, .hevc),
    Expected("Game of Thrones S08E06 The Iron Throne 1080p AMZN WEB-DL DDP5.1 H.264-GoT", "Game of Thrones", "S8E6", 1080, .web, .avc),
    Expected("Better.Call.Saul.S06E01E02.1080p.WEB.h264-GROUP", "Better Call Saul", "S6E1-2", 1080, .web, .avc),
    Expected("The.Office.US.S09E23.Finale.720p.WEB-DL.DD5.1.H.264-GROUP", "The Office US", "S9E23", 720, .web, .avc),
    Expected("Shogun.2024.S01E10.A.Dream.of.a.Dream.2160p.DSNP.WEB-DL.DDP5.1.Atmos.DV.HDR.H.265-FLUX", "Shogun", "S1E10", 2160, .web, .hevc, hdr: true),
    Expected("Bluey.2018.S03E49.The.Sign.1080p.DSNP.WEB-DL.DDP5.1.H.264-NTb", "Bluey", "S3E49", 1080, .web, .avc),
    Expected("La.Casa.de.Papel.S05E10.SPANISH.1080p.NF.WEB-DL.DDP5.1.x264-GROUP", "La Casa de Papel", "S5E10", 1080, .web, .avc),
    Expected("Tatort - Folge 1234 - Das Ende (2023) 720p", "Tatort", "E1234", 720),
    Expected("Les Revenants Saison 2 Épisode 8 FRENCH 720p HDTV", "Les Revenants", "S2E8", 720, .tv),
    Expected("Cuéntame cómo pasó - Temporada 22 [HDTV][Cap.2207][Español Castellano]", "Cuentame como paso", "S22E7", nil, .tv),
    Expected("Il Commissario Montalbano Stagione 1 Episodio 2 iTALiAN 720p", "Il Commissario Montalbano", "S1E2", 720),
    Expected("Sintonia 2ª Temporada Episódio 3 1080p WEB-DL", "Sintonia", "S2E3", 1080, .web),
    Expected("Пацаны / The Boys / Сезон: 4 / Серии: 1-3 из 8 (Эрик Крипке) [2024, США, фантастика, боевик, WEB-DLRip] MVO (LostFilm)", "The Boys", "S4E1-3", nil, .web),
    Expected("Мастер и Маргарита (2024) WEB-DL 1080p", "Мастер и Маргарита", "", 1080, .web),
    Expected("Слово пацана. Кровь на асфальте (1 сезон: 1-8 серии из 8) [2023, WEB-DL 1080p]", "Слово пацана. Кровь на асфальте", "S1E1-8", 1080, .web),
    Expected("Слово пацана 5 серия", "Слово пацана", "E5"),
    Expected("Ojciec Mateusz - odcinek 345 [PL] 720p", "Ojciec Mateusz", "E345", 720),
    Expected("Ranczo sezon 10 odcinek 5", "Ranczo", "S10E5"),
    Expected("Kuruluş Osman 5. Sezon 3. Bölüm 1080p", "Kuruluş Osman", "S5E3", 1080),
    Expected("Baantjer seizoen 3 aflevering 7", "Baantjer", "S3E7"),
    Expected("Bron säsong 2 avsnitt 4 720p", "Bron", "S2E4", 720),
    Expected("Sorjonen kausi 3 jakso 2 1080p", "Sorjonen", "S3E2", 1080),
    Expected("Il Paradiso delle Signore Puntata 150", "Il Paradiso delle Signore", "E150"),
    Expected("[Lilith-Raws] 葬送のフリーレン 第28話 [Baha][WEB-DL][1080p][AVC AAC][CHT][MP4]", "葬送のフリーレン", "E28", 1080, .web, .avc),
    Expected("[NC-Raws] 物語シリーズ 第2期 - 05 (B-Global 1920x1080 HEVC AAC MKV)", "物語シリーズ", "S2E5", 1080, nil, .hevc),
    Expected("進撃の巨人 シーズン3 第5話", "進撃の巨人", "S3E5"),
    Expected("놀라운 토요일 E300 240106 1080p-NEXT", "놀라운 토요일", "E300", 1080),
    Expected("더 글로리 시즌2 3화 1080p", "더 글로리", "S2E3", 1080),
    Expected("나 혼자만 레벨업 2기 5화", "나 혼자만 레벨업", "S2E5"),
    Expected("[字幕组] 庆余年 第二季 第05集 4K", "庆余年", "S2E5", 2160),
    Expected("[字幕组] 狂飙 第十二集", "狂飙", "E12"),
    Expected("繁花 第15集 2160p WEB-DL HEVC", "繁花", "E15", 2160, .web, .hevc),
    Expected("【喵萌奶茶屋】★01月新番★[Frieren][05][1080p][简日双语]", "Frieren", "E5", 1080),
    Expected("Panchayat Season 3 Episode 5 Hindi 1080p AMZN WEB-DL", "Panchayat", "S3E5", 1080, .web),
    Expected("पंचायत सीज़न 3 एपिसोड 5 1080p", "पंचायत", "S3E5", 1080),
    Expected("Jeopardy 2024 03 15 720p HDTV x264-NTb", "Jeopardy", "2024-03-15", 720, .tv, .avc),
    Expected("Tagesschau 15.03.2024 20:00 Uhr", "Tagesschau", "2024-03-15"),
    Expected("The Late Show with Stephen Colbert 2024-03-15 Guest 1080p WEB h264", "The Late Show with Stephen Colbert", "2024-03-15", 1080, .web, .avc),
    Expected("Jimmy.Kimmel.2024.03.15.Guest.720p.WEB.h264-JEBAITED", "Jimmy Kimmel", "2024-03-15", 720, .web, .avc),
    Expected("The Bear Season 3 Complete 1080p HULU WEB-DL", "The Bear", "S3", 1080, .web),
    Expected("Planet.Earth.Season.2.Episode.5.720p.HDTV", "Planet Earth", "S2E5", 720, .tv),
    Expected("Taskmaster Series 16 Episode 3 720p HDTV", "Taskmaster", "S16E3", 720, .tv),
    Expected("Tokyo Ghoul 2nd Season - 05 [720p]", "Tokyo Ghoul", "S2E5", 720),
    Expected("Overlord Second Season - 03", "Overlord", "S2E3"),
    Expected("[Judas] Vinland Saga (Season 2) [1080p][HEVC x265 10bit][Multi-Subs] (Batch)", "Vinland Saga", "S2", 1080, nil, .hevc),
    Expected("[SubsPlease] Mushoku Tensei S2 - 13 (1080p) [ABCD1234].mkv", "Mushoku Tensei", "S2E13", 1080),
    Expected("{AnimeRG} Naruto Shippuden - 500 [720p]", "Naruto Shippuden", "E500", 720),
    Expected("[Group] Ao no Hako S01E05v2 [1080p]", "Ao no Hako", "S1E5", 1080, version: 1),
    Expected("Frieren Beyond Journeys End Episode 28 English Dub 1080p", "Frieren Beyond Journeys End", "E28", 1080),
    Expected("Dune.Part.Two.2024.2160p.WEB-DL.DDP5.1.Atmos.DV.HDR.H.265-FLUX", "Dune", "P2", 2160, .web, .hevc, hdr: true),
    Expected("Harry Potter and the Deathly Hallows Part 2 2011 1080p BluRay x264", "Harry Potter and the Deathly Hallows", "P2", 1080, .bluray, .avc),
    Expected("Das Boot Teil 2 German 1080p", "Das Boot", "P2", 1080),
    Expected("Kitchen Nightmares #05 720p", "Kitchen Nightmares", "E5", 720),
    Expected("Running Man EP.700 240512 1080p", "Running Man", "E700", 1080),
    Expected("Ninja Warrior Ep 12 HDTV", "Ninja Warrior", "E12", nil, .tv),
    Expected("La Promesa - Capitulo 312 [HDTV][1080p]", "La Promesa", "E312", 1080, .tv),
    Expected("Doctor Who (2023) S01E03 720p WEB", "Doctor Who", "S1E3", 720, .web),
    Expected("The Real Housewives of Atlanta S15E10 720p WEB h264-BAE", "The Real Housewives of Atlanta", "S15E10", 720, .web, .avc),
    Expected("Yellowstone.2018.S05E08.REAL.PROPER.1080p.WEB.h264-GROUP", "Yellowstone", "S5E8", 1080, .web, .avc, version: 2),
    Expected("Web Therapy S04E05 720p HDTV x264", "Web Therapy", "S4E5", 720, .tv, .avc),
    Expected("severance.s02e05.1080p.web.h264-ntb", "Severance", "S2E5", 1080, .web, .avc),
    Expected("Severance S02 E05 1080p", "Severance", "S2E5", 1080),
    Expected("Severance.S02.E05.1080p", "Severance", "S2E5", 1080),
    Expected("Severance S2 EP05 720p", "Severance", "S2E5", 720),
    Expected("Seinfeld 1x02-1x03 The Stake Out HDTV", "Seinfeld", "S1E2-3", nil, .tv),
    Expected("The.Last.of.Us.S01E08-09.1080p.WEB.h264-GROUP", "The Last of Us", "S1E8-9", 1080, .web, .avc),
    Expected("Reacher.S02E01-E03.1080p.AMZN.WEB-DL.DDP5.1.H.264-FLUX", "Reacher", "S2E1-3", 1080, .web, .avc),
    Expected("Mr & Mrs Smith S01E01 2160p AMZN WEB-DL", "Mr. & Mrs. Smith", "S1E1", 2160, .web),
    Expected("9-1-1.S07E05.1080p.WEB.h264-GROUP", "9-1-1", "S7E5", 1080, .web, .avc),
    Expected("The.100.S07E16.720p.HDTV.x264-SVA", "The 100", "S7E16", 720, .tv, .avc),
    Expected("24.S09E01.720p.HDTV.x264-IMMERSE", "24", "S9E1", 720, .tv, .avc),
    Expected("1883.S01E01.1080p.WEB.h264-GROUP", "1883", "S1E1", 1080, .web, .avc),
    Expected("1923.S01E01.2160p.WEB.h265-GROUP", "1923", "S1E1", 2160, .web, .hevc),
    Expected("Friends S01E01 DVDRip XviD-GROUP", "Friends", "S1E1", nil, .dvd, .xvid),
    Expected("The.Matrix.1999.1080p.BluRay.x264-GROUP", "The Matrix", "", 1080, .bluray, .avc),
    Expected("Your Name 2016 BD1080p x265", "Your Name", "", 1080, .bluray, .hevc),
    Expected("Oppenheimer 2023 2160p UHD BluRay REMUX HDR HEVC Atmos-GROUP", "Oppenheimer", "", 2160, .remux, .hevc, hdr: true),
    Expected("Deadpool and Wolverine 2024 1080p HDCAM x264-GROUP", "Deadpool and Wolverine", "", 1080, .cam, .avc),
    Expected("Godzilla x Kong The New Empire 2024 TS 720p", "Godzilla x Kong The New Empire", "", 720, .cam),
  ]

  @Test func readsThreeHundredTitles() {
    let all = Self.everyWay + Self.hard
    #expect(all.count >= 300)
    for expected in all { Self.check(expected) }
  }

  /// A title with names in two languages belongs to both, and to nothing else.
  @Test func namesInTwoLanguages() {
    let release = ReleaseName("Пацаны / The Boys / Сезон: 4 / Серии: 1-3 из 8 [2024, WEB-DL 1080p]")
    #expect(release.belongs(to: "Пацаны"))
    #expect(release.belongs(to: "the boys"))
    #expect(!release.belongs(to: "The Bear"))
    #expect(!release.belongs(to: ""))
  }

  @Test func namesAreComparedWithoutTheirLooks() {
    #expect(ReleaseName.key("Law & Order (2019)") == "law and order")
    #expect(ReleaseName.key("LAW.AND.ORDER") == "law and order")
    #expect(ReleaseName.key("Grey’s Anatomy") == "greys anatomy")
    #expect(ReleaseName.key("Amélie") == ReleaseName.key("AMELIE"))
    // A year alone is a name.
    #expect(ReleaseName.key("1883") == "1883")
  }

  @Test func titlesWithoutAnEpisode() {
    for title in ["Ubuntu 24.04 LTS Desktop amd64", "Debian 12.5.0 amd64 netinst", "Sprite Fright (2021) 2160p", "Big Buck Bunny 1080p"] {
      #expect(ReleaseName(title).episode == nil, "\(title)")
    }
  }

  @Test func episodesAsPeopleReadThem() {
    #expect(ReleaseName("Show S01E02").episode?.title == "S01E02")
    #expect(ReleaseName("Show S01E02-E04").episode?.title == "S01E02-E04")
    #expect(ReleaseName("[Group] Show - 28 [1080p]").episode?.title == "E28")
    #expect(ReleaseName("Show S01-S03 1080p").episode?.title == "S01-S03")
    #expect(ReleaseName("Show 2024.03.15 720p").episode?.title == "2024-03-15")
    // Each episode of several counts on its own, and numbers without a season count as the first season's.
    #expect(ReleaseName("Show S01E02-E04").episode?.keys == ["S1E2", "S1E3", "S1E4"])
    #expect(ReleaseName("[Group] Show - 28 [1080p]").episode?.keys == ["S1E28"])
  }

  /// A hostile title can't make a release stand for thousands of episodes.
  @Test func hostileTitlesStaySmall() {
    #expect((ReleaseName("Show S01E01-E9999").episode?.keys.count ?? 0) <= 500)
    let long = String(repeating: "Show S01E01 ", count: 10_000)
    #expect(ReleaseName(long).show.count <= 256)
    #expect(ReleaseName(String(repeating: "[", count: 5_000)).episode == nil)
    #expect(ReleaseName("").episode == nil)
  }

  @Test func whereASeriesBegins() {
    #expect(SeriesStart("S03E01") == .episode(season: 3, episode: 1))
    #expect(SeriesStart("3x01") == .episode(season: 3, episode: 1))
    #expect(SeriesStart("Season 2") == .episode(season: 2, episode: 1))
    #expect(SeriesStart("2024-03-01") == .date(year: 2024, month: 3, day: 1))
    #expect(SeriesStart("nothing") == nil)
  }
}
