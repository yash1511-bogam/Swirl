import Foundation
import Testing

@testable import ServerCore

@Suite("Converting for other devices", .timeLimit(.minutes(1)))
struct ConversionTests {
  @Test func offersTheWebPagesQualities() {
    #expect(ConversionProfile.all.map(\.name) == ["1080p", "720p", "480p", "audio"])
    #expect(ConversionProfile.named("720p")?.height == 720)
    #expect(ConversionProfile.named("audio")?.type == "audio/mp4")
    #expect(ConversionProfile.named("480p")?.type == "video/mp4")
    for unknown in ["4k", "", "720P", "720p "] { #expect(ConversionProfile.named(unknown) == nil) }
  }

  @Test func startsWithinTheFilm() {
    #expect(ConversionProfile.start(nil) == 0)
    #expect(ConversionProfile.start(12.5) == 12.5)
    #expect(ConversionProfile.start(-30) == 0)
    #expect(ConversionProfile.start(1e9) == 172_800)
    #expect(ConversionProfile.start(.nan) == 0)
    #expect(ConversionProfile.start(.infinity) == 0)
  }

  @Test func asksFFmpegForSmallStepsIntoItsOutput() throws {
    let video = try #require(ConversionProfile.named("720p")).arguments(source: "http://127.0.0.1:5000/a/Film.mkv", start: -4, threads: 99)
    let input = try #require(video.firstIndex(of: "-i"))
    #expect(video[input + 1] == "http://127.0.0.1:5000/a/Film.mkv")
    // Where it starts comes before the input, so that FFmpeg skips there instead of converting what's before.
    let skip = try #require(video.firstIndex(of: "-ss"))
    #expect(skip < input)
    #expect(video[skip + 1] == "0.000")
    #expect(video.contains("-force_key_frames"))
    #expect(video.contains("scale=-2:min(720\\,ih)"))
    let threads = try #require(video.firstIndex(of: "-threads")), level = try #require(video.firstIndex(of: "-loglevel"))
    #expect(video[threads + 1] == "16")
    #expect(video[level + 1] == "error")
    #expect(video.suffix(3) == ["-f", "mp4", "pipe:1"])
    #expect(video.contains("frag_keyframe+empty_moov+default_base_moof"))

    let audio = try #require(ConversionProfile.named("audio")).arguments(source: "http://127.0.0.1:5000/a/Song.flac", start: 61.25, threads: 0, tellsLength: true)
    let from = try #require(audio.firstIndex(of: "-ss")), pieces = try #require(audio.firstIndex(of: "-frag_duration"))
    let audioThreads = try #require(audio.firstIndex(of: "-threads")), audioLevel = try #require(audio.firstIndex(of: "-loglevel"))
    #expect(audio[from + 1] == "61.250")
    #expect(audio.contains("-vn"))
    #expect(audio[pieces + 1] == "2000000")
    #expect(!audio.contains("libx264"))
    #expect(audio[audioThreads + 1] == "1")
    #expect(audio[audioLevel + 1] == "info")
    // Nothing a person gives reaches FFmpeg but the engine's own address, which the guard checks again.
    #expect(audio.filter { $0.hasPrefix("http") } == ["http://127.0.0.1:5000/a/Song.flac"])
  }

  @Test func readsOnlyTheLengthFromFFmpegsWords() {
    let words = """
      Input #0, matroska,webm, from 'http://localhost:5000/a/Secret%20Film.mkv':
        Metadata:
          title           : Duration: 99:00:00.00, which a tag may say
        Duration: 01:02:03.50, start: 0.000000, bitrate: N/A
        Stream #0:0: Video: hevc (Main 10), yuv420p10le, 3840x2160
      """
    #expect(ConversionProfile.length(in: words) == 3_723.5)
    #expect(ConversionProfile.length(in: "  Duration: 00:00:10.00, start: 0.000000") == 10)
    // Not complete yet, unknown, or no time at all.
    #expect(ConversionProfile.length(in: "Input #0\n  Duration: 00:42:1") == nil)
    #expect(ConversionProfile.length(in: "\n  Duration: N/A, start: 0.000000") == nil)
    #expect(ConversionProfile.length(in: "\n  Duration: 00:00:00.00, start: 0") == nil)
    #expect(ConversionProfile.length(in: "\n  Duration: 00:61:00.00, start: 0") == nil)
    #expect(ConversionProfile.length(in: "\n  Duration: -1:00:00.00, start: 0") == nil)
    #expect(ConversionProfile.length(in: "\n  Duration: 9999:00:00.00, start: 0") == nil)
    #expect(ConversionProfile.length(in: "\n    Duration: 00:10:00.00, start: 0") == nil)
    #expect(ConversionProfile.length(in: "") == nil)
  }
}
