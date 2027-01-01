import Foundation
import SwirlCLI

// swirl: see Server/CommandLine/SwirlCLI/Run.swift, and Docs/SERVER.md ("The command line") for people.
let code = await SwirlCommandLine.main(Array(CommandLine.arguments.dropFirst()))
exit(code)
