import Darwin
import Foundation
import Synchronization

/// A program that a measurement starts: the engine under test, the simulated peers, another client. Its lines on standard
/// output arrive as a stream, standard error goes to a log, and it can be told things on standard input.
public final class ChildProcess: @unchecked Sendable {
  // `Process` isn't Sendable. It's only touched here, and `run` happens before anything else can see it.
  private let process: Process
  private let input: FileHandle?
  private let exit: ExitState
  public let pid: pid_t
  /// Lines of standard output, without their line feed. Ends when the program closes it.
  public let lines: AsyncStream<String>
  public let name: String

  /// The children ignore SIGPIPE, and so must whoever starts them: a child that ended would end the parent too when it's told
  /// something.
  /// - Parameters:
  ///   - log: Where standard error goes, and standard output too if `readsOutput` is false.
  ///   - readsInput: Whether `send` can be used.
  public init(
    _ name: String, executable: URL, arguments: [String], environment: [String: String]? = nil, workingDirectory: URL? = nil, log: URL,
    readsOutput: Bool = true, readsInput: Bool = false
  ) throws {
    let process = Process()
    process.executableURL = executable
    process.arguments = arguments
    if let environment { process.environment = environment }
    if let workingDirectory { process.currentDirectoryURL = workingDirectory }
    try FileManager.default.createDirectory(at: log.deletingLastPathComponent(), withIntermediateDirectories: true)
    FileManager.default.createFile(atPath: log.path, contents: nil)
    let logHandle = try FileHandle(forWritingTo: log)
    defer { try? logHandle.close() }
    process.standardError = logHandle
    let output = Pipe()
    if readsOutput { process.standardOutput = output } else { process.standardOutput = logHandle }
    let inputPipe = readsInput ? Pipe() : nil
    if let inputPipe { process.standardInput = inputPipe } else { process.standardInput = FileHandle.nullDevice }
    let exit = ExitState()
    process.terminationHandler = { finished in exit.finished(finished.terminationStatus) }
    try process.run()
    let (stream, continuation) = AsyncStream<String>.makeStream(bufferingPolicy: .bufferingNewest(10_000))
    self.process = process
    self.exit = exit
    self.name = name
    pid = process.processIdentifier
    input = inputPipe?.fileHandleForWriting
    lines = stream
    if readsOutput {
      // The thread reads from a descriptor of its own, which stays open after this object and its pipe are gone.
      Self.readLines(from: fcntl(output.fileHandleForReading.fileDescriptor, F_DUPFD_CLOEXEC, 0), into: continuation, name: name)
    } else {
      continuation.finish()
    }
  }

  /// Splits what arrives into lines on a thread of its own, so that a child that writes a lot never waits for the parent.
  private static func readLines(from descriptor: Int32, into continuation: AsyncStream<String>.Continuation, name: String) {
    let thread = Thread {
      var buffer = [UInt8](repeating: 0, count: 1 << 16)
      var pending: [UInt8] = []
      while true {
        let count = buffer.withUnsafeMutableBytes { Darwin.read(descriptor, $0.baseAddress, $0.count) }
        if count < 0, errno == EINTR { continue }
        guard count > 0 else { break }
        pending.append(contentsOf: buffer[0..<count])
        while let newline = pending.firstIndex(of: 10) {
          continuation.yield(String(decoding: pending[..<newline], as: UTF8.self))
          pending.removeSubrange(...newline)
        }
        // A line that never ends isn't one of ours.
        if pending.count > 1 << 20 { pending.removeAll() }
      }
      if !pending.isEmpty { continuation.yield(String(decoding: pending, as: UTF8.self)) }
      continuation.finish()
      Darwin.close(descriptor)
    }
    thread.name = "Swirl.lines.\(name)"
    thread.start()
  }

  public var isRunning: Bool { exit.status == nil }
  public var exitStatus: Int32? { exit.status }

  /// Writes one line to the child's standard input. False if it doesn't read any more.
  @discardableResult
  public func send(_ line: String) -> Bool {
    guard let input else { return false }
    do {
      try input.write(contentsOf: Data((line + "\n").utf8))
      return true
    } catch {
      return false
    }
  }

  public func closeInput() { try? input?.close() }

  /// Waits until it has ended. Nil if that takes longer than `timeout` seconds.
  @discardableResult
  public func waitForExit(timeout: Double) async -> Int32? {
    let exit = self.exit
    return await withTaskGroup(of: Int32?.self) { group in
      group.addTask { await exit.wait() }
      group.addTask {
        try? await Task.sleep(for: .seconds(timeout))
        return nil
      }
      let first = await group.next() ?? nil
      group.cancelAll()
      return first
    }
  }

  /// Asks it to end, and makes it after `grace` seconds.
  public func stop(grace: Double = 10) async {
    guard isRunning else { return }
    closeInput()
    if await waitForExit(timeout: min(grace, 2)) != nil { return }
    kill(pid, SIGTERM)
    if await waitForExit(timeout: grace) != nil { return }
    kill(pid, SIGKILL)
    await waitForExit(timeout: 5)
  }

  /// Runs a short command and returns what it wrote, at most 4 MB of it.
  public static func output(of executable: String, _ arguments: [String], timeout: Double = 30, environment: [String: String]? = nil) throws -> String {
    let process = Process()
    process.executableURL = URL(filePath: executable)
    process.arguments = arguments
    if let environment { process.environment = environment }
    let pipe = Pipe()
    process.standardOutput = pipe
    process.standardError = FileHandle.nullDevice
    process.standardInput = FileHandle.nullDevice
    try process.run()
    let pid = process.processIdentifier
    let timer = DispatchWorkItem { kill(pid, SIGKILL) }
    DispatchQueue.global(qos: .utility).asyncAfter(deadline: .now() + timeout, execute: timer)
    var data = Data()
    let reader = pipe.fileHandleForReading
    while let chunk = try reader.read(upToCount: 1 << 16), !chunk.isEmpty {
      if data.count < 4 << 20 { data.append(chunk.prefix((4 << 20) - data.count)) }
    }
    process.waitUntilExit()
    timer.cancel()
    return String(decoding: data, as: UTF8.self)
  }
}

/// How a child ended, and who waits for it.
final class ExitState: Sendable {
  private let state = Mutex<(status: Int32?, waiters: [UUID: CheckedContinuation<Int32?, Never>])>((nil, [:]))

  var status: Int32? { state.withLock { $0.status } }

  func finished(_ status: Int32) {
    let waiters = state.withLock { s -> [CheckedContinuation<Int32?, Never>] in
      s.status = status
      defer { s.waiters = [:] }
      return Array(s.waiters.values)
    }
    for waiter in waiters { waiter.resume(returning: status) }
  }

  /// The exit status, or nil if the waiting task was cancelled first.
  func wait() async -> Int32? {
    let id = UUID()
    return await withTaskCancellationHandler {
      await withCheckedContinuation { (continuation: CheckedContinuation<Int32?, Never>) in
        let now: Int32?? = state.withLock { s in
          if let status = s.status { return .some(status) }
          if Task.isCancelled { return .some(nil) }
          s.waiters[id] = continuation
          return .none
        }
        if let now { continuation.resume(returning: now) }
      }
    } onCancel: {
      let waiter = state.withLock { $0.waiters.removeValue(forKey: id) }
      waiter?.resume(returning: nil)
    }
  }
}
