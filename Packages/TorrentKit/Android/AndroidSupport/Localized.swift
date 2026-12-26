import Foundation
import Synchronization

/// Messages in the person's language. The app hands them over when it starts, taken from the same String
/// Catalog as on Apple's platforms. The key is the English text, with %@ and %lld where values go.
public enum Localization {
  private static let strings = Mutex<[String: String]>([:])

  public static func use(_ translations: [String: String]) { strings.withLock { $0 = translations } }

  fileprivate static func text(_ key: String, _ values: [String]) -> String {
    let format = strings.withLock { $0[key] } ?? key
    guard !values.isEmpty else { return format }
    var result = "", rest = format[...], next = 0
    while let mark = rest.firstMatch(of: /%(?:(\d+)\$)?(?:@|lld|%)/) {
      result += rest[..<mark.range.lowerBound]
      if mark.output.0.hasSuffix("%") {
        result += "%"
      } else {
        // Languages with another word order number their values: %2$@.
        let index = mark.output.1.flatMap { Int($0) }.map { $0 - 1 } ?? next
        next += 1
        if values.indices.contains(index) { result += values[index] }
      }
      rest = rest[mark.range.upperBound...]
    }
    return result + rest
  }
}

/// What `String(localized:)` takes.
public struct LocalizedText: ExpressibleByStringInterpolation {
  public struct StringInterpolation: StringInterpolationProtocol {
    var key = "", values: [String] = []
    public init(literalCapacity: Int, interpolationCount: Int) {}
    public mutating func appendLiteral(_ literal: String) { key += literal.replacing("%", with: "%%") }
    public mutating func appendInterpolation(_ value: some BinaryInteger) {
      key += "%lld"
      values.append("\(value)")
    }
    public mutating func appendInterpolation(_ value: some StringProtocol) {
      key += "%@"
      values.append(String(value))
    }
  }

  let key: String, values: [String]
  public init(stringLiteral value: String) { (key, values) = (value, []) }
  public init(stringInterpolation: StringInterpolation) { (key, values) = (stringInterpolation.key, stringInterpolation.values) }
}

extension String {
  public init(localized text: LocalizedText) { self = Localization.text(text.key, text.values) }
}
