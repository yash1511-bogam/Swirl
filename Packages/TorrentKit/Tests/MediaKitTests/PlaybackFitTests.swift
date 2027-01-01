#if os(macOS)
import Foundation
import Testing
@testable import MediaKit

/// Converting on a Mac for a paired device while it plays (PlaybackFit.swift): what FFmpeg is told, which nothing runs here.
@Suite("Converting for paired devices", .timeLimit(.minutes(1)))
struct PlaybackFitTests {
  private static let film = """
    Input #0, matroska,webm, from 'http://127.0.0.1:50000/x/Film.webm':
      Duration: 01:30:00.00, start: 0.000000, bitrate: 2078 kb/s
      Stream #0:0(eng): Video: vp9 (Profile 0), yuv420p(tv, bt709), 1920x1080, 24 fps, 24 tbr, 1k tbn (default)
      Stream #0:1(eng): Audio: opus, 48000 Hz, stereo, fltp (default)
    At least one output file must be specified
    """
  private let address = URL(string: "http://127.0.0.1:50000/x/Film.webm")!

  private static func value(after flag: String, in arguments: [String]) -> String? {
    arguments.firstIndex(of: flag).flatMap { $0 + 1 < arguments.count ? arguments[$0 + 1] : nil }
  }

  private static func values(after flag: String, in arguments: [String]) -> [String] {
    arguments.indices.filter { arguments[$0] == flag && $0 + 1 < arguments.count }.map { arguments[$0 + 1] }
  }

  @Test func hasSwirlServersQualities() {
    #expect(PlaybackFit.all.map(\.name) == ["1080p", "720p", "480p", "audio"])
    #expect(PlaybackFit.all.map(\.height) == [1080, 720, 480, nil])
    #expect(PlaybackFit.named("4k") == nil)
  }

  @Test func convertsThePictureToTheQualitysSize() throws {
    let shape = MediaShape(description: Self.film), fit = try #require(PlaybackFit.named("720p"))
    let job = try #require(PlaybackJob(converting: address, shape, to: fit, from: 95.5))
    let arguments = job.arguments
    #expect(job.fit == "720p")
    #expect(shape.length == 5_400)
    // Only the engine's address on this Mac, by plain http, and only kinds of files that hold films.
    #expect(Self.value(after: "-protocol_whitelist", in: arguments) == "http,tcp")
    #expect(Self.value(after: "-i", in: arguments) == address.absoluteString)
    #expect(Self.value(after: "-ss", in: arguments) == "95.500")
    #expect(Self.values(after: "-map", in: arguments) == ["0:0", "0:1"])
    #expect(Self.value(after: "-c:v", in: arguments) == "h264_videotoolbox")
    #expect(Self.value(after: "-vf", in: arguments) == "scale=-2:min(720\\,ih)")
    #expect(Self.value(after: "-b:v", in: arguments) == "3000k")
    #expect(Self.value(after: "-maxrate", in: arguments) == "3000k")
    #expect(Self.value(after: "-force_key_frames", in: arguments) == "expr:gte(t,n_forced*2)")
    #expect(Self.value(after: "-c:a", in: arguments) == "aac")
    #expect(Self.value(after: "-b:a", in: arguments) == "128k")
    #expect(Self.value(after: "-movflags", in: arguments) == "frag_keyframe+empty_moov+default_base_moof")
    #expect(Array(arguments.suffix(3)) == ["-f", "mp4", "pipe:1"])
    // Its own time begins where it starts, as Swirl Server's does, rather than the film's as for this Mac's player.
    #expect(!arguments.contains("-copyts"))
  }

  @Test func keepsOnlyTheSoundForAudio() throws {
    let fit = try #require(PlaybackFit.named("audio"))
    let job = try #require(PlaybackJob(converting: address, MediaShape(description: Self.film), to: fit, from: 0))
    let arguments = job.arguments
    #expect(Self.values(after: "-map", in: arguments) == ["0:1"])
    #expect(!arguments.contains("-c:v"))
    #expect(!arguments.contains("-hwaccel"))
    #expect(!arguments.contains("-ss"))
    #expect(Self.value(after: "-b:a", in: arguments) == "160k")
    #expect(Self.value(after: "-frag_duration", in: arguments) == "2000000")
  }

  @Test func refusesAFilmWithNothingToKeep() throws {
    let silent = MediaShape(description: "  Duration: 00:00:10.00, start: 0.000000\n  Stream #0:0: Video: h264 (High), yuv420p, 1280x720, 25 fps\n")
    let audio = try #require(PlaybackFit.named("audio")), picture = try #require(PlaybackFit.named("720p"))
    #expect(PlaybackJob(converting: address, silent, to: audio, from: 0) == nil)
    #expect(PlaybackJob(converting: address, MediaShape(description: "nothing"), to: picture, from: 0) == nil)
  }

  @Test func startsWithinTwoDays() throws {
    let fit = try #require(PlaybackFit.named("480p")), shape = MediaShape(description: Self.film)
    #expect(PlaybackJob(converting: address, shape, to: fit, from: -30)?.arguments.contains("-ss") == false)
    #expect(PlaybackJob(converting: address, shape, to: fit, from: .infinity)?.arguments.contains("-ss") == false)
    #expect(PlaybackJob(converting: address, shape, to: fit, from: 1e9).flatMap { Self.value(after: "-ss", in: $0.arguments) } == "172800.000")
  }

  @Test func theServiceTakesOnlyQualitiesThatExist() throws {
    let fit = try #require(PlaybackFit.named("1080p"))
    var job = try #require(PlaybackJob(converting: address, MediaShape(description: Self.film), to: fit, from: 0))
    #expect(job.hasKnownFit)
    job.fit = "8k; rm -rf"
    #expect(!job.hasKnownFit)
    // This Mac's own player asks for none.
    job.fit = nil
    #expect(job.hasKnownFit)
  }
}
#endif
