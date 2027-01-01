import Foundation

/// The few command-line options the tools have: `--name value`, `--name=value`, flags without a value, and the rest in order.
public struct Arguments: Sendable {
  public enum Problem: Error, CustomStringConvertible, Equatable {
    case unknown(String)
    case missingValue(String)
    case invalid(String, String)

    public var description: String {
      switch self {
      case .unknown(let name): "There's no option --\(name)."
      case .missingValue(let name): "--\(name) needs a value."
      case .invalid(let name, let value): "“\(value)” isn't a valid value for --\(name)."
      }
    }
  }

  public private(set) var positional: [String] = []
  private var values: [String: [String]] = [:]
  private var flags: Set<String> = []

  /// - Parameters:
  ///   - flags: Options that take no value.
  ///   - options: Options that take one, and may be given more than once.
  public init(_ arguments: [String], flags known: Set<String>, options: Set<String>) throws {
    var index = 0
    while index < arguments.count {
      let argument = arguments[index]
      index += 1
      guard argument.hasPrefix("--"), argument.count > 2 else {
        positional.append(argument)
        continue
      }
      let body = argument.dropFirst(2)
      if let equals = body.firstIndex(of: "=") {
        let name = String(body[..<equals]), value = String(body[body.index(after: equals)...])
        guard options.contains(name) else { throw Problem.unknown(name) }
        values[name, default: []].append(value)
      } else if known.contains(String(body)) {
        flags.insert(String(body))
      } else if options.contains(String(body)) {
        guard index < arguments.count else { throw Problem.missingValue(String(body)) }
        values[String(body), default: []].append(arguments[index])
        index += 1
      } else {
        throw Problem.unknown(String(body))
      }
    }
  }

  public func flag(_ name: String) -> Bool { flags.contains(name) }
  /// The last one given.
  public func value(_ name: String) -> String? { values[name]?.last }
  /// Every one given, with commas splitting a value into several.
  public func list(_ name: String) -> [String] {
    (values[name] ?? []).flatMap { $0.split(separator: ",").map { $0.trimmingCharacters(in: .whitespaces) } }.filter { !$0.isEmpty }
  }

  public func int(_ name: String, default fallback: Int, in range: ClosedRange<Int> = 0...Int.max) throws -> Int {
    guard let text = value(name) else { return fallback }
    guard let number = Int(text), range.contains(number) else { throw Problem.invalid(name, text) }
    return number
  }

  public func double(_ name: String, default fallback: Double, in range: ClosedRange<Double> = 0...Double.greatestFiniteMagnitude) throws -> Double {
    guard let text = value(name) else { return fallback }
    guard let number = Double(text), number.isFinite, range.contains(number) else { throw Problem.invalid(name, text) }
    return number
  }
}
