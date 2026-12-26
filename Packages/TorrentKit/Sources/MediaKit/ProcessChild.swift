#if os(Android)
import Android
#endif
import Foundation
import Synchronization

/// A running tool of a `ProcessChain`, with just the pipes it's given.
final class ProcessChild: Sendable {
  #if os(iOS)
  private struct State {
    var status: Int32?
    var isStopped = false
  }
  private let state = Mutex(State())
  private let isOver = DispatchSemaphore(value: 0)

  init(_ step: ProcessChain.Step, inputs: [Int32], output: Int32, errors: Int32, environment: [String: String], folder: URL) throws {
    guard let tool = InsideTools.tool(step.tool) else { throw MediaError.toolsMissing }
    let inputs = inputs.map { dup($0) }, output = dup(output), errors = dup(errors)
    // There, "pipe:3" and on are the inputs, and "pipe:1" is the output. Here they have whatever number is free.
    let arguments = step.arguments.map { argument in
      if argument == "pipe:1" { return "pipe:\(output)" }
      if argument.hasPrefix("pipe:"), let number = Int(argument.dropFirst(5)), inputs.indices.contains(number - 3) { return "pipe:\(inputs[number - 3])" }
      return argument
    }
    let thread = Thread { [self] in
      let status = tool.run(arguments, folder: folder, output: output, errors: errors) { [self] in state.withLock { $0.isStopped } }
      for end in inputs + [output, errors] { close(end) }
      state.withLock { $0.status = status }
      isOver.signal()
    }
    thread.stackSize = 8 << 20
    thread.qualityOfService = .utility
    thread.start()
  }

  func stop() { state.withLock { $0.isStopped = true } }

  func wait() -> Int32 {
    isOver.wait()
    return state.withLock { $0.status ?? 0 }
  }
  #else
  private let id: pid_t

  /// Foundation's `Process` can only pass on three pipes.
  init(_ step: ProcessChain.Step, inputs: [Int32], output: Int32, errors: Int32, environment: [String: String], folder: URL) throws {
    #if os(Android)
    // These are pointers there, which the calls below set.
    var actions = posix_spawn_file_actions_t(bitPattern: 1)!
    posix_spawn_file_actions_init(&actions)
    var made: posix_spawnattr_t?
    posix_spawnattr_init(&made)
    guard var attributes = made else { throw MediaError.other(String(cString: strerror(ENOMEM))) }
    #else
    var actions: posix_spawn_file_actions_t?
    var attributes: posix_spawnattr_t?
    posix_spawn_file_actions_init(&actions)
    posix_spawnattr_init(&attributes)
    #endif
    defer {
      posix_spawn_file_actions_destroy(&actions)
      posix_spawnattr_destroy(&attributes)
    }
    // Everything else this app has open stays closed to it.
    posix_spawnattr_setflags(&attributes, Int16(POSIX_SPAWN_CLOEXEC_DEFAULT | POSIX_SPAWN_SETSIGDEF))
    var signals = sigset_t()
    sigfillset(&signals)
    posix_spawnattr_setsigdefault(&attributes, &signals)
    posix_spawn_file_actions_addopen(&actions, 0, "/dev/null", O_RDONLY, 0)
    // Out of the way first, so none of the numbers below is still in use.
    let copies = (inputs + [output, errors]).map { fcntl($0, F_DUPFD_CLOEXEC, 32) }
    defer { for copy in copies { close(copy) } }
    posix_spawn_file_actions_adddup2(&actions, copies[inputs.count], 1)
    posix_spawn_file_actions_adddup2(&actions, copies[inputs.count + 1], 2)
    for number in inputs.indices { posix_spawn_file_actions_adddup2(&actions, copies[number], Int32(3 + number)) }
    #if os(macOS)
    posix_spawn_file_actions_addchdir(&actions, folder.path)
    #endif

    var arguments: [UnsafeMutablePointer<CChar>?] = ([step.tool.path] + step.arguments).map { strdup($0) } + [nil]
    var variables: [UnsafeMutablePointer<CChar>?] = environment.map { strdup("\($0.key)=\($0.value)") } + [nil]
    defer { for text in arguments + variables { free(text) } }
    var id: pid_t = 0
    #if os(Android)
    var finalActions = Optional(actions), finalAttributes = Optional(attributes)
    let status = posix_spawn(&id, step.tool.path, &finalActions, &finalAttributes, &arguments, &variables)
    #else
    let status = posix_spawn(&id, step.tool.path, &actions, &attributes, &arguments, &variables)
    #endif
    guard status == 0 else { throw MediaError.other(String(cString: strerror(status))) }
    self.id = id
  }

  func stop() { kill(id, SIGTERM) }

  func wait() -> Int32 {
    var status: Int32 = 0
    while waitpid(id, &status, 0) == -1, errno == EINTR {}
    return status
  }
  #endif
}
