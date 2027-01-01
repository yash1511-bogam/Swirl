#if os(Android)
import Android
#elseif os(Linux)
import CLinux
import Glibc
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
    let actions = SpawnSetting(), attributes = SpawnSetting()
    posix_spawn_file_actions_init(actions.pointer())
    posix_spawnattr_init(attributes.pointer())
    defer {
      posix_spawn_file_actions_destroy(actions.pointer())
      posix_spawnattr_destroy(attributes.pointer())
    }
    #elseif os(Linux)
    var actions = posix_spawn_file_actions_t()
    var attributes = posix_spawnattr_t()
    posix_spawn_file_actions_init(&actions)
    posix_spawnattr_init(&attributes)
    defer {
      posix_spawn_file_actions_destroy(&actions)
      posix_spawnattr_destroy(&attributes)
    }
    #else
    var actions: posix_spawn_file_actions_t?
    var attributes: posix_spawnattr_t?
    posix_spawn_file_actions_init(&actions)
    posix_spawnattr_init(&attributes)
    defer {
      posix_spawn_file_actions_destroy(&actions)
      posix_spawnattr_destroy(&attributes)
    }
    #endif
    // Everything else this app has open stays closed to it.
    #if os(Linux)
    // glibc has no flag for that: what's open is closed by an action instead (below).
    let flags = Int16(POSIX_SPAWN_SETSIGDEF)
    #else
    let flags = Int16(POSIX_SPAWN_CLOEXEC_DEFAULT | POSIX_SPAWN_SETSIGDEF)
    #endif
    var signals = sigset_t()
    sigfillset(&signals)
    // Out of the way first, so none of the numbers below is still in use.
    let copies = (inputs + [output, errors]).map { fcntl($0, F_DUPFD_CLOEXEC, 32) }
    defer { for copy in copies { close(copy) } }
    // What each copy becomes: the output, the errors, and then the inputs.
    let numbers = inputs.indices.map { Int32(3 + $0) } + [1, 2]
    #if os(Android)
    posix_spawnattr_setflags(attributes.pointer(), flags)
    posix_spawnattr_setsigdefault(attributes.pointer(), &signals)
    posix_spawn_file_actions_addopen(actions.pointer(), 0, "/dev/null", O_RDONLY, 0)
    for (copy, number) in zip(copies, numbers) { posix_spawn_file_actions_adddup2(actions.pointer(), copy, number) }
    #elseif os(Linux)
    posix_spawnattr_setflags(&attributes, flags)
    posix_spawnattr_setsigdefault(&attributes, &signals)
    posix_spawn_file_actions_addopen(&actions, 0, "/dev/null", O_RDONLY, 0)
    for (copy, number) in zip(copies, numbers) { posix_spawn_file_actions_adddup2(&actions, copy, number) }
    let moved = swirl_spawn_change_folder(&actions, folder.path)
    guard moved == 0 else { throw MediaError.other(String(cString: strerror(moved))) }
    // Older C libraries can't, and then what Swirl opened with O_CLOEXEC, which is everything, still closes.
    _ = swirl_spawn_close_from(&actions, Int32(3 + inputs.count))
    #else
    posix_spawnattr_setflags(&attributes, flags)
    posix_spawnattr_setsigdefault(&attributes, &signals)
    posix_spawn_file_actions_addopen(&actions, 0, "/dev/null", O_RDONLY, 0)
    for (copy, number) in zip(copies, numbers) { posix_spawn_file_actions_adddup2(&actions, copy, number) }
    posix_spawn_file_actions_addchdir(&actions, folder.path)
    #endif

    var arguments: [UnsafeMutablePointer<CChar>?] = ([step.tool.path] + step.arguments).map { strdup($0) } + [nil]
    var variables: [UnsafeMutablePointer<CChar>?] = environment.map { strdup("\($0.key)=\($0.value)") } + [nil]
    defer { for text in arguments + variables { free(text) } }
    var id: pid_t = 0
    #if os(Android)
    let status = posix_spawn(&id, step.tool.path, actions.constant(), attributes.constant(), &arguments, &variables)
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

#if os(Android)
/// One of the two settings `posix_spawn` takes. They're pointers there, and its headers don't agree on whether they can
/// be empty, so this fits either way.
private final class SpawnSetting {
  private let storage = UnsafeMutableRawPointer.allocate(byteCount: MemoryLayout<OpaquePointer?>.size, alignment: MemoryLayout<OpaquePointer?>.alignment)
  init() { storage.initializeMemory(as: OpaquePointer?.self, repeating: nil, count: 1) }
  deinit { storage.deallocate() }
  func pointer<T>() -> UnsafeMutablePointer<T> { storage.assumingMemoryBound(to: T.self) }
  func constant<T>() -> UnsafePointer<T> { UnsafePointer(pointer()) }
}
#endif
