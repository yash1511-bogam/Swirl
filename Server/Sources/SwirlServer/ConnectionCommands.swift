import Foundation
import Glibc

/// `swirl-server connections …`: the server's cloud connections. The command line `swirl` beside this program lists, adds,
/// changes, tests and removes them through the server's socket (Docs/SERVER.md, "Cloud connections"), and this runs it in its
/// place with the same settings file, so that both say and do the same. Its passwords and keys are read there, without being
/// shown or from standard input, and never taken as arguments. The socket's permissions decide who may, as for every command.
enum ConnectionCommands {
  static func run(_ config: String?, _ rest: [String]) -> Int32 {
    let program = Defaults.prefix + "/bin/swirl"
    guard access(program, X_OK) == 0 else {
      Logging.say("The command line swirl isn't beside swirl-server, at \(program). Install the whole package, or run swirl connections.")
      return 69
    }
    let arguments = ["swirl", "connections"] + rest + (config.map { ["--config", $0] } ?? [])
    // They live until the program is replaced: execv only returns when it couldn't start it.
    let pointers: [UnsafeMutablePointer<CChar>?] = arguments.map { strdup($0) } + [nil]
    execv(program, pointers)
    Logging.say("\(program) couldn't be started: \(String(cString: strerror(errno)))")
    return 71
  }
}
