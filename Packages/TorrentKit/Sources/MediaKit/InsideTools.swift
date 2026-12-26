import Foundation
import Synchronization

/// A tool that runs inside the app, for iOS, which doesn't let apps start other programs. The app sets these when it
/// starts. Called on a thread of its own.
public protocol InsideTool: Sendable {
  /// - Parameters:
  ///   - output: File descriptors to write to, in place of a program's own.
  ///   - isCancelled: Asked often. Once true, the tool should tidy up and return.
  /// - Returns: 0 if all went well, like a program.
  func run(_ arguments: [String], folder: URL?, output: Int32, errors: Int32, isCancelled: @escaping @Sendable () -> Bool) -> Int32
}

public enum InsideTools {
  private static let tools = Mutex<[String: any InsideTool]>([:])

  public static func use(ytdlp: any InsideTool, ffmpeg: any InsideTool) {
    tools.withLock { $0 = ["yt-dlp_macos": ytdlp, "ffmpeg": ffmpeg] }
  }
  static func tool(_ url: URL) -> (any InsideTool)? { tools.withLock { $0[url.lastPathComponent] } }
}

#if os(iOS)
/// The parts of macOS's `Process` that this module uses, for tools inside the app.
final class Process: @unchecked Sendable {
  enum TerminationReason { case exit, uncaughtSignal }

  var executableURL: URL?
  var arguments: [String]?
  var environment: [String: String]?
  var currentDirectoryURL: URL?
  var standardInput: Any?
  var standardOutput: Any?
  var standardError: Any?
  var terminationHandler: (@Sendable (Process) -> Void)?

  private let status = Mutex<Int32?>(nil)
  private let isStopped = Mutex(false)

  var isRunning: Bool { status.withLock { $0 == nil } }
  var terminationStatus: Int32 { status.withLock { $0 ?? 0 } }
  var terminationReason: TerminationReason { .exit }

  func run() throws {
    guard let executableURL, let tool = InsideTools.tool(executableURL) else { throw MediaError.toolsMissing }
    // Copies, so each end closes exactly once whatever happens to the pipes.
    func end(_ target: Any?) -> Int32 {
      if let pipe = target as? Pipe {
        let copy = dup(pipe.fileHandleForWriting.fileDescriptor)
        try? pipe.fileHandleForWriting.close()
        return copy
      }
      return open("/dev/null", O_WRONLY)
    }
    let output = end(standardOutput), errors = end(standardError), arguments = arguments ?? [], folder = currentDirectoryURL
    let thread = Thread { [self] in
      let result = tool.run(arguments, folder: folder, output: output, errors: errors) { [self] in isStopped.withLock { $0 } }
      close(output)
      close(errors)
      status.withLock { $0 = result }
      terminationHandler?(self)
    }
    thread.stackSize = 8 << 20
    thread.qualityOfService = .utility
    thread.start()
  }

  func interrupt() { isStopped.withLock { $0 = true } }
  func terminate() { interrupt() }
}
#endif
