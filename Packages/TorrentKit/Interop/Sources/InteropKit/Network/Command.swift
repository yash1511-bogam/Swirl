import Foundation

/// Runs a program to its end, with a time limit, and keeps what it wrote.
public enum Command {
  public struct Result: Sendable {
    public var status: Int32
    public var output: String
    public var errors: String
  }

  /// How much of a program's output is kept. Builds can say a lot.
  static let maximumOutput = 8 << 20

  public static func run(
    _ arguments: [String], in directory: URL? = nil, environment: [String: String] = [:], timeout: Duration = .seconds(600)
  ) async throws -> Result {
    let process = Process()
    process.executableURL = URL(filePath: "/usr/bin/env")
    process.arguments = arguments
    if let directory { process.currentDirectoryURL = directory }
    var merged = ProcessInfo.processInfo.environment
    for (key, value) in environment { merged[key] = value }
    process.environment = merged
    let output = Pipe()
    let errors = Pipe()
    process.standardOutput = output
    process.standardError = errors
    process.standardInput = FileHandle.nullDevice
    let (ended, continuation) = AsyncStream<Int32>.makeStream()
    process.terminationHandler = { finished in
      continuation.yield(finished.terminationStatus)
      continuation.finish()
    }
    try process.run()
    // Both pipes are read while the program runs; one that fills up would stop it.
    let outputHandle = Unchecked(output.fileHandleForReading)
    let errorHandle = Unchecked(errors.fileHandleForReading)
    let collectOutput = Task.detached { readAll(outputHandle.value) }
    let collectErrors = Task.detached { readAll(errorHandle.value) }
    let running = Unchecked(process)
    let watchdog = Task {
      try await Task.sleep(for: timeout)
      running.value.terminate()
    }
    var status: Int32 = -1
    for await code in ended { status = code }
    watchdog.cancel()
    let result = Result(status: status, output: await collectOutput.value, errors: await collectErrors.value)
    if case .success = await watchdog.result { throw InteropError.timedOut(arguments.joined(separator: " ")) }
    return result
  }

  /// Fails with the program's own words when it doesn't succeed.
  @discardableResult
  public static func check(
    _ arguments: [String], in directory: URL? = nil, environment: [String: String] = [:], timeout: Duration = .seconds(600)
  ) async throws -> String {
    let result = try await run(arguments, in: directory, environment: environment, timeout: timeout)
    guard result.status == 0 else {
      let said = (result.errors.isEmpty ? result.output : result.errors).trimmingCharacters(in: .whitespacesAndNewlines)
      throw InteropError.setup("\(arguments.joined(separator: " ")) failed (\(result.status)): \(said.suffix(2000))")
    }
    return result.output
  }

  static func readAll(_ handle: FileHandle) -> String {
    var data = Data()
    while true {
      let chunk = handle.availableData
      if chunk.isEmpty { break }
      if data.count < maximumOutput { data.append(chunk.prefix(maximumOutput - data.count)) }
    }
    return String(decoding: data, as: UTF8.self)
  }
}

/// Foundation's process and file handle types predate Sendable. Each one here is used by one task at a time.
struct Unchecked<Value>: @unchecked Sendable {
  let value: Value
  init(_ value: Value) { self.value = value }
}
