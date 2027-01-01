import Foundation
import Glibc

// Swirl Server: see Commands.swift, and Docs/SERVER.md for owners.
let code = await Commands.main(Array(CommandLine.arguments.dropFirst()))
exit(code)
