import Foundation
import MediaKit

/// yt-dlp and FFmpeg inside the app. `embed.sh` puts their frameworks there, and they're only loaded when they're first
/// needed, so they cost nothing until then.
enum VideoTools {
  /// Tells MediaKit about them. Call once when the app starts.
  static func register() { InsideTools.use(ytdlp: YTDLPInside(), ffmpeg: FFmpegInside()) }

  /// Has modules.zip and cacert.pem.
  static let resources = Bundle.main.bundleURL.appending(path: "Tools", directoryHint: .isDirectory)

  fileprivate typealias Stopped = @convention(c) (UnsafeMutableRawPointer?) -> Int32
  fileprivate typealias Arguments = UnsafePointer<UnsafePointer<CChar>?>
  fileprivate typealias YTDLP = @convention(c) (UnsafePointer<CChar>, Int32, Arguments, Int32, Int32, Stopped, UnsafeMutableRawPointer?) -> Int32
  fileprivate typealias FFmpeg = @convention(c) (Int32, Arguments, Int32, Stopped, UnsafeMutableRawPointer?) -> Int32

  fileprivate static func function<T>(_ name: String, _ type: T.Type) -> T? {
    guard let library, let symbol = dlsym(library, name) else { return nil }
    return unsafeBitCast(symbol, to: type)
  }
  private nonisolated(unsafe) static let library: UnsafeMutableRawPointer? = {
    let path = Bundle.main.bundleURL.appending(path: "Frameworks/SwirlTools.framework/SwirlTools").path
    return dlopen(path, RTLD_NOW | RTLD_LOCAL)
  }()

  fileprivate final class Cancellation {
    let isCancelled: @Sendable () -> Bool
    init(_ isCancelled: @escaping @Sendable () -> Bool) { self.isCancelled = isCancelled }
  }
  fileprivate static let ask: Stopped = { Unmanaged<Cancellation>.fromOpaque($0!).takeUnretainedValue().isCancelled() ? 1 : 0 }

  /// Calls something with C's idea of a list of arguments.
  fileprivate static func with(
    _ arguments: [String], _ isCancelled: @escaping @Sendable () -> Bool, _ body: (Int32, Arguments, UnsafeMutableRawPointer) -> Int32
  ) -> Int32 {
    let copies = arguments.map { UnsafePointer(strdup($0)) }
    defer { for copy in copies { free(UnsafeMutableRawPointer(mutating: copy)) } }
    let cancellation = Cancellation(isCancelled)
    return withExtendedLifetime(cancellation) {
      (copies + [nil]).withUnsafeBufferPointer { body(Int32(arguments.count), $0.baseAddress!, Unmanaged.passUnretained(cancellation).toOpaque()) }
    }
  }

  fileprivate static func missing(_ errors: Int32) -> Int32 {
    let text = "ERROR: Video & Audio’s tools aren’t in this build.\n"
    _ = text.withCString { write(errors, $0, strlen($0)) }
    return 1
  }
}

private struct YTDLPInside: InsideTool {
  func run(_ arguments: [String], folder: URL?, output: Int32, errors: Int32, isCancelled: @escaping @Sendable () -> Bool) -> Int32 {
    guard let ytdlp = VideoTools.function("swirl_ytdlp", VideoTools.YTDLP.self) else { return VideoTools.missing(errors) }
    return VideoTools.with(arguments, isCancelled) { ytdlp(VideoTools.resources.path, $0, $1, output, errors, VideoTools.ask, $2) }
  }
}

private struct FFmpegInside: InsideTool {
  func run(_ arguments: [String], folder: URL?, output: Int32, errors: Int32, isCancelled: @escaping @Sendable () -> Bool) -> Int32 {
    guard let ffmpeg = VideoTools.function("swirl_ffmpeg", VideoTools.FFmpeg.self) else { return VideoTools.missing(errors) }
    return VideoTools.with(arguments, isCancelled) { ffmpeg($0, $1, errors, VideoTools.ask, $2) }
  }
}
