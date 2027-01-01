import BenchKit
import BenchScenarios
import BenchSwarm
import Darwin
import Foundation

// A process that ended mustn't end this one when it's told something.
signal(SIGPIPE, SIG_IGN)

var status: Int32 = 2
do {
  status = try await Commands.main(Array(CommandLine.arguments.dropFirst()))
} catch {
  Commands.error("\(error)")
}
exit(status)
