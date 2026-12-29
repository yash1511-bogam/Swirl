#if os(macOS)
import AVFoundation
import Foundation
import Testing
@testable import MediaKit

/// Playing files that macOS's player can't open by itself.
@Suite("Live playback", .timeLimit(.minutes(2)))
struct LivePlaybackTests {
  private static let film = """
    Input #0, matroska,webm, from 'http://127.0.0.1:50000/x/Film.mkv':
      Duration: 02:11:07.25, start: 0.000000, bitrate: 2078 kb/s
      Stream #0:0(tel): Video: hevc (Main 10), yuv420p10le(tv, bt709), 1920x804 [SAR 1:1 DAR 160:67], 24 fps, 24 tbr, 1k tbn (default)
      Stream #0:1(tel): Audio: eac3 (Dolby Digital Plus), 48000 Hz, 5.1(side), fltp, 192 kb/s
      Stream #0:2(tel): Audio: aac (LC), 48000 Hz, stereo, fltp (default)
      Stream #0:3(eng): Subtitle: subrip (srt)
      Stream #0:4: Video: mjpeg (Baseline), yuvj444p(pc), 600x900, 90k tbr, 90k tbn (attached pic)
    At least one output file must be specified
    """

  @Test func readsWhatIsInAFile() throws {
    let shape = MediaShape(description: Self.film)
    #expect(shape.duration == 7867.25)
    #expect(shape.pictures == [.init(index: 0, codec: "hevc", pixels: "yuv420p10le", isDefault: true)])
    #expect(shape.sounds.map(\.codec) == ["eac3", "aac"])
    let plan = try #require(PlaybackPlan(shape))
    #expect(!plan.converts && plan.picture == 0 && plan.sound == 2)
  }

  /// Nothing is converted that a Mac can play, because people are asked about that.
  @Test func onlyConvertsWhatNoMacCanPlay() throws {
    func plan(_ picture: String?, _ sound: String?, pixels: String = "yuv420p") throws -> PlaybackPlan {
      try #require(PlaybackPlan(
        MediaShape(duration: 60, pictures: picture.map { [.init(index: 0, codec: $0, pixels: pixels)] } ?? [], sounds: sound.map { [.init(index: 1, codec: $0)] } ?? []),
        decodes: { _ in false }))
    }
    for picture in ["h264", "hevc", "vp9"] { for sound in ["aac", "ac3", "eac3", "flac", "alac", "opus"] { #expect(try !plan(picture, sound).converts, "\(picture) \(sound)") } }
    #expect(try !plan("hevc", "aac", pixels: "yuv420p10le").converts)
    #expect(try !plan("h264", nil).converts && !plan(nil, "flac").converts)
    #expect(try plan("h264", "dts").soundWork == .convert && plan("h264", "dts").pictureWork == .keep)
    #expect(try plan("h264", "aac", pixels: "yuv420p10le").converts && plan("mpeg4", "aac").converts && plan("av1", "opus").converts && plan(nil, "vorbis").converts)
    #expect(PlaybackPlan(MediaShape(duration: 60)) == nil)
  }

  @Test func cutsWhereAPictureCanStart() {
    #expect(LivePlayback.cuts([0, 2.5, 5, 10.4, 12, 16.5, 29.6], duration: 30) == [0, 10.4, 16.5])
    #expect(LivePlayback.cuts(nil, duration: 20) == [0, 6, 12, 18] && LivePlayback.cuts(nil, duration: 18.5) == [0, 6, 12])
    #expect(LivePlayback.cuts(nil, duration: 3) == [0])
    let list = LivePlayback.playlist(cuts: [0, 10.4], duration: 12)
    #expect(list.contains("#EXT-X-TARGETDURATION:11\n") && list.contains("#EXTINF:10.40000,\n0.m4s\n#EXTINF:1.60000,\n1.m4s\n#EXT-X-ENDLIST"))
  }

  @Test func onlyReadsWhatTheAppServes() throws {
    let plan = try #require(PlaybackPlan(MediaShape(description: Self.film)))
    for (address, isLocal) in [("http://127.0.0.1:5000/x/a.mkv", true), ("http://example.org/a.mkv", false), ("file:///etc/passwd", false)] {
      #expect(PlaybackJob(id: "1", address: URL(string: address)!, plan: plan, start: 0, step: 6).isLocal == isLocal)
    }
  }

  /// A small MKV, put together by hand: its list of pictures is at the end, behind the film itself.
  @Test func findsTheListOfPictures() async throws {
    func element(_ id: [UInt8], _ body: [UInt8]) -> [UInt8] { id + [0x08, UInt8(body.count >> 24 & 255), UInt8(body.count >> 16 & 255), UInt8(body.count >> 8 & 255), UInt8(body.count & 255)] + body }
    func number(_ value: Int, _ count: Int = 4) -> [UInt8] { (0..<count).reversed().map { UInt8(value >> ($0 * 8) & 255) } }
    func seek(_ id: [UInt8], _ place: Int) -> [UInt8] { element([0x4D, 0xBB], element([0x53, 0xAB], id) + element([0x53, 0xAC], number(place))) }
    let info = element([0x15, 0x49, 0xA9, 0x66], element([0x2A, 0xD7, 0xB1], number(1_000_000)) + element([0x44, 0x89], number(Int(Float(20_000).bitPattern))))
    let tracks = element([0x16, 0x54, 0xAE, 0x6B], element([0xAE], element([0xD7], [1]) + element([0x83], [2])) + element([0xAE], element([0xD7], [2]) + element([0x83], [1])))
    let film = element([0x1F, 0x43, 0xB6, 0x75], [UInt8](repeating: 7, count: 200_000))
    func point(_ time: Int, _ track: UInt8) -> [UInt8] { element([0xBB], element([0xB3], number(time)) + element([0xB7], element([0xF7], [track]))) }
    let cues = element([0x1C, 0x53, 0xBB, 0x6B], point(0, 2) + point(4_000, 1) + point(5_500, 2) + point(12_000, 2))
    let length = element([0x11, 0x4D, 0x9B, 0x74], seek([0x1C, 0x53, 0xBB, 0x6B], 0)).count
    let list = element([0x11, 0x4D, 0x9B, 0x74], seek([0x1C, 0x53, 0xBB, 0x6B], length + info.count + tracks.count + film.count))
    let file = Data(element([0x1A, 0x45, 0xDF, 0xA3], [0]) + element([0x18, 0x53, 0x80, 0x67], list + info + tracks + film + cues))
    let index = try #require(try await MatroskaIndex { offset, count in file.dropFirst(Int(offset)).prefix(count) })
    #expect(index.keyframes == [0, 5.5, 12] && index.duration == 20)
    #expect(try await MatroskaIndex { _, _ in Data("RIFF, so not an MKV".utf8) } == nil)
  }
}
#endif
