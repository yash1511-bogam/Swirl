/// A message for `Logger`, with the same rules as Apple's `OSLogMessage`: text and other values are left out unless they're
/// marked as public, numbers and truth values are shown unless they're marked as private, and a hash mask shows a value that
/// can be told apart from others in the same run of the app, but not read. So nobody's names, addresses, links or passwords
/// reach Android's log, which every app with the right to read it sees whole.
///
/// It has nothing of Android in it, so the engine's tests on a Mac check it too (`Tests/NetworkRouteTests/AndroidLogMessage.swift`
/// is a link to this file).
public struct LogMessage: ExpressibleByStringInterpolation, Sendable {
  /// What a value in a message may show, as `OSLogPrivacy` on Apple's systems.
  public struct Privacy: Sendable, Equatable {
    enum Level: Sendable, Equatable { case auto, `public`, `private`, sensitive }

    /// How a value that isn't shown is replaced.
    public struct Mask: Sendable, Equatable {
      let hashes: Bool
      /// A hash of the value, the same for the same value while the app runs, and different in every run.
      public static let hash = Mask(hashes: true)
      public static let none = Mask(hashes: false)
    }

    let level: Level
    let mask: Mask

    public static let auto = Privacy(level: .auto, mask: .none)
    public static let `public` = Privacy(level: .public, mask: .none)
    public static let `private` = Privacy(level: .private, mask: .none)
    public static let sensitive = Privacy(level: .sensitive, mask: .none)
    public static func auto(mask: Mask) -> Privacy { Privacy(level: .auto, mask: mask) }
    public static func `private`(mask: Mask) -> Privacy { Privacy(level: .private, mask: mask) }
    public static func sensitive(mask: Mask) -> Privacy { Privacy(level: .sensitive, mask: mask) }

    /// Whether a value of this kind is shown. Numbers are by default, text isn't.
    func shows(byDefault: Bool) -> Bool {
      switch level {
      case .public: true
      case .private, .sensitive: false
      case .auto: byDefault
      }
    }
  }

  public struct StringInterpolation: StringInterpolationProtocol, Sendable {
    var text = ""

    public init(literalCapacity: Int, interpolationCount: Int) { text.reserveCapacity(literalCapacity + interpolationCount * 9) }
    public mutating func appendLiteral(_ literal: String) { text += literal }

    public mutating func appendInterpolation(_ value: some BinaryInteger, privacy: Privacy = .auto) {
      append("\(value)", privacy, byDefault: true)
    }
    public mutating func appendInterpolation(_ value: Double, privacy: Privacy = .auto) { append("\(value)", privacy, byDefault: true) }
    public mutating func appendInterpolation(_ value: Bool, privacy: Privacy = .auto) { append("\(value)", privacy, byDefault: true) }
    public mutating func appendInterpolation(_ value: String, privacy: Privacy = .auto) { append(value, privacy, byDefault: false) }
    public mutating func appendInterpolation(_ value: some CustomStringConvertible, privacy: Privacy = .auto) {
      append(value.description, privacy, byDefault: false)
    }
    /// Errors say what they're about, which can be a file, a server or a link: they're shown like text.
    public mutating func appendInterpolation(_ value: any Error, privacy: Privacy = .auto) {
      append(String(describing: value), privacy, byDefault: false)
    }

    private mutating func append(_ value: String, _ privacy: Privacy, byDefault: Bool) {
      if privacy.shows(byDefault: byDefault) {
        text += value
      } else if privacy.mask.hashes {
        text += "<mask.hash: '\(Self.hash(of: value))'>"
      } else {
        text += "<private>"
      }
    }

    /// Swift's `Hasher` starts from a random key in every process, which never leaves it: a hash can't be compared with one
    /// of another run or another phone, and can't be turned back into the value, however short the value is.
    static func hash(of value: String) -> String {
      var hasher = Hasher()
      hasher.combine(value)
      let number = UInt64(bitPattern: Int64(hasher.finalize()))
      let digits = String(number, radix: 16)
      return String(repeating: "0", count: max(0, 16 - digits.count)) + digits
    }
  }

  /// What's written, with every value that may not be shown left out.
  public let text: String

  public init(stringLiteral value: String) { text = value }
  public init(stringInterpolation: StringInterpolation) { text = stringInterpolation.text }
}
