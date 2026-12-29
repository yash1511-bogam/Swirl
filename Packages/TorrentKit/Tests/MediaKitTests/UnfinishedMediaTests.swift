import Foundation
import Testing
@testable import MediaKit

/// What a pause, a crash or a strange site leaves behind.
@Suite("Unfinished media")
struct UnfinishedMediaTests {
  private func left(_ files: [String], audio: AudioFormat? = nil, video: VideoFormat = .mp4) throws -> [String: String] {
    let folder = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
    try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: folder) }
    for file in files { try Data(file.utf8).write(to: folder.appending(path: file)) }
    var options = MediaOptions()
    options.videoFormat = video
    if let audio { (options.kind, options.audioFormat) = (.audio, audio) }
    MediaRunner.removeUnfinishedConversion(in: folder, MediaJob(id: UUID().uuidString, url: "https://example.org", options: options, isCompatible: true, bytesPerSecond: nil))
    let names = try FileManager.default.contentsOfDirectory(atPath: folder.path)
    return try Dictionary(uniqueKeysWithValues: names.map { ($0, try String(contentsOf: folder.appending(path: $0), encoding: .utf8)) })
  }

  /// Both files are only there while one is made from the other.
  @Test func startsCutOffConversionsAgain() throws {
    #expect(try left(["A v1.5.mp3", "A v1.5.webm"], audio: .mp3).keys.sorted() == ["A v1.5.webm"])
    #expect(try left(["A.opus", "A.webm"], audio: .original).keys.sorted() == ["A.webm"])
    #expect(try left(["A.ogg", "A.webm"], audio: .vorbis).keys.sorted() == ["A.webm"])
    #expect(try left(["A.m4a", "A.webm"], audio: .alac).keys.sorted() == ["A.webm"])
    #expect(try left(["A.m4a", "A.webm"], audio: .aac).keys.sorted() == ["A.webm"])
    #expect(try left(["A.m4a", "A.aac"], audio: .aac).keys.sorted() == ["A.m4a"])
    #expect(try left(["A.webm", "A.mkv"], video: .webm).keys.sorted() == ["A.mkv"])
    // It converts to the same kind, so what it began with has another name.
    #expect(try left(["A.m4a", "A.orig.m4a"], audio: .m4a) == ["A.m4a": "A.orig.m4a"])
  }

  @Test func keepsWhatIsComplete() throws {
    for files in [["A.mp3"], ["A.mp3", "A.webp"], ["A.mp3", "B.webm"], ["A.mp3", "A.webm.part"], ["A.mp3", "A.en.vtt"]] {
      #expect(try left(files, audio: .mp3).keys.sorted() == files.sorted())
    }
    for files in [["A.mp4"], ["A.f137.mp4", "A.f140.m4a"], ["A.f137.mp4", "A.f140.m4a", "A.temp.mp4"]] { #expect(try left(files).keys.sorted() == files.sorted()) }
    #expect(try left(["A.mkv", "A.mp4"], video: .original).count == 2)
  }

  /// Numbers that are too large for the app used to end it.
  @Test func survivesStrangeNumbers() throws {
    let numbers = ["1e300", "-1e300", "9223372036854775807", "-5", "18446744073709551616", "0.5"]
    for number in numbers {
      let json = """
        {"title": "A", "duration": \(number), "formats": [
          {"ext": "mp4", "height": 720, "fps": \(number), "vcodec": "avc1", "acodec": "none", "filesize": \(number), "url": "https://example.org/a"},
          {"ext": "m4a", "vcodec": "none", "acodec": "mp4a", "filesize_approx": \(number), "url": "https://example.org/b"}]}
        """
      let info = try YTDLP.info(from: Data(json.utf8))
      #expect(info.qualities.first?.height == 720)
      #expect((info.qualities.first?.bytes ?? 0) >= 0)
      _ = try JSONDecoder().decode(MediaPipeline.Selection.self, from: Data(#"{"title": "A", "ext": "webm", "vcodec": "vp9", "duration": \#(number), "filesize": \#(number)}"#.utf8))
    }
    for number in numbers + ["inf", "-inf", "nan", "NA", ""] {
      var parser = OutputParser()
      _ = parser.parse(OutputParser.total + number)
      for format in ["1", "2", "3"] {
        guard case .progress(let progress) = parser.parse("\(OutputParser.progress)downloading|\(number)|\(number)|\(number)|\(number)|\(format)") else { continue }
        #expect(progress.receivedBytes >= 0 && progress.bytesPerSecond.isFinite)
      }
    }
  }
}
