import Foundation

/// A regular expression for titles, which no pattern can make take forever.
///
/// Engines that try one way after another and go back when it fails need longer with every character for patterns such as
/// `(a+)+$`, until they never end. This one follows every way at once, as an automaton (Thompson's construction, matched like
/// RE2 and Go do), so its work grows only with the length of the title times the size of the pattern. A budget of steps, a
/// deadline and cancelling its task stop it all the same, and the pattern then counts as stopped, never as a match.
/// Back-references and lookaround can't work that way, so a pattern that has them is refused when it's made, with a reason.
///
/// Capital letters don't count unless the pattern begins with `(?-i)`. `^` and `$` are the beginning and end of the title.
public struct TitlePattern: Sendable, Hashable {
  public enum Problem: Error, Sendable, Hashable, LocalizedError {
    case empty
    case tooLong
    case tooComplex
    case backReference
    case lookaround
    case notSupported(String)
    /// At this character, counted from 1.
    case invalid(at: Int)

    public var errorDescription: String? {
      switch self {
      case .empty: String(localized: "The pattern is empty.")
      case .tooLong: String(localized: "The pattern is too long. Patterns can have up to 1,000 characters.")
      case .tooComplex: String(localized: "The pattern is too complex. Make it shorter, or let it repeat less.")
      case .backReference: String(localized: "Patterns can’t refer back to what a group found, because that can make them take forever.")
      case .lookaround: String(localized: "Patterns can’t look ahead or behind, as (?=…) does, because that can make them take forever.")
      case .notSupported(let what): String(localized: "Patterns can’t use “\(what)”.")
      case .invalid(let position): String(localized: "The pattern has a mistake at character \(position).")
      }
    }
  }

  public enum Outcome: Sendable, Hashable {
    case match, noMatch
    /// It took more steps or time than it may, or its task was cancelled.
    case stopped
  }

  public let source: String
  private let program: [Instruction]
  private let sets: [ScalarSet]
  private let isCaseSensitive: Bool

  public static let maximumLength = 1_000
  static let maximumProgram = 20_000
  static let maximumRepeat = 1_000
  /// Steps one title may take: plenty for a sensible pattern, and still only milliseconds.
  public static let defaultBudget = 2_000_000

  public init(_ source: String) throws(Problem) {
    let scalars = Array(source.unicodeScalars)
    guard !scalars.isEmpty else { throw .empty }
    guard scalars.count <= Self.maximumLength else { throw .tooLong }
    var parser = PatternParser(scalars)
    let tree = try parser.parse()
    var compiler = PatternCompiler(isCaseSensitive: parser.isCaseSensitive)
    try compiler.emit(tree)
    compiler.program.append(.match)
    self.source = source
    program = compiler.program
    sets = compiler.sets
    isCaseSensitive = parser.isCaseSensitive
  }

  public static func == (lhs: TitlePattern, rhs: TitlePattern) -> Bool { lhs.source == rhs.source }
  public func hash(into hasher: inout Hasher) { hasher.combine(source) }

  /// Matches with the usual budget, or nil if it was stopped.
  public func matches(_ text: String) -> Bool? {
    var budget = Self.defaultBudget
    switch evaluate(PatternSubject(text), budget: &budget) {
    case .match: return true
    case .noMatch: return false
    case .stopped: return nil
    }
  }

  /// Looks for the pattern anywhere in the title.
  /// - Parameters:
  ///   - budget: Steps it may take. What it takes is subtracted, and it stops at 0.
  ///   - deadline: When it stops anyway.
  public func evaluate(_ subject: PatternSubject, budget: inout Int, deadline: ContinuousClock.Instant? = nil) -> Outcome {
    guard budget > 0 else { return .stopped }
    var current = Threads(capacity: program.count), next = Threads(capacity: program.count)
    var stack: [Int] = []
    var steps = 0
    defer { budget = max(0, budget - steps) }

    /// Adds a state and everything it leads to without reading a character. True once the pattern is complete.
    func add(_ start: Int, at position: Int, to list: inout Threads) -> Bool {
      stack.append(start)
      while let pc = stack.popLast() {
        guard list.insert(pc) else { continue }
        steps += 1
        switch program[pc] {
        case .split(let first, let second):
          stack.append(second)
          stack.append(first)
        case .jump(let target): stack.append(target)
        case .assert(let assertion): if subject.holds(assertion, at: position) { stack.append(pc + 1) }
        case .match:
          stack.removeAll(keepingCapacity: true)
          return true
        case .scalar, .any, .set: list.waiting.append(pc)
        }
      }
      return false
    }

    if add(0, at: 0, to: &current) { return .match }
    for position in 0..<subject.count {
      let scalar = subject.scalars[position], lower = subject.lower[position], upper = subject.upper[position]
      for pc in current.waiting {
        steps += 1
        let advances: Bool
        switch program[pc] {
        case .scalar(let wanted): advances = wanted == scalar || (!isCaseSensitive && wanted == lower)
        case .any: advances = scalar != "\n"
        case .set(let index, let negated):
          let set = sets[index]
          let isInside = set.contains(scalar) || (!isCaseSensitive && (set.contains(lower) || set.contains(upper)))
          advances = isInside != negated
        default: advances = false
        }
        if advances, add(pc + 1, at: position + 1, to: &next) { return .match }
      }
      // A match can begin anywhere.
      if add(0, at: position + 1, to: &next) { return .match }
      swap(&current, &next)
      next.clear()
      if steps > budget { return .stopped }
      if position % 32 == 0 {
        if Task.isCancelled { return .stopped }
        if let deadline, ContinuousClock.now >= deadline { return .stopped }
      }
    }
    return .noMatch
  }
}

/// A title prepared once for every pattern that's tried on it.
public struct PatternSubject: Sendable {
  let scalars: [Unicode.Scalar]
  let lower: [Unicode.Scalar]
  let upper: [Unicode.Scalar]
  /// Whether each character belongs to a word, for `\b`.
  private let isWord: [Bool]

  /// Titles are only searched this far.
  public static let maximumLength = 2_048

  public init(_ text: String) {
    scalars = Array(text.unicodeScalars.prefix(Self.maximumLength))
    lower = scalars.map(ScalarSet.lower)
    upper = scalars.map(ScalarSet.upper)
    isWord = scalars.map(ScalarSet.isWord)
  }

  var count: Int { scalars.count }

  func holds(_ assertion: Assertion, at position: Int) -> Bool {
    switch assertion {
    case .start: return position == 0
    case .end: return position == scalars.count
    case .wordBoundary, .notWordBoundary:
      let before = position > 0 && isWord[position - 1], after = position < scalars.count && isWord[position]
      return (before != after) == (assertion == .wordBoundary)
    }
  }
}

enum Assertion: Sendable, Hashable {
  case start, end, wordBoundary, notWordBoundary
}

private enum Instruction: Sendable, Hashable {
  case scalar(Unicode.Scalar)
  case any
  case set(Int, negated: Bool)
  case split(Int, Int)
  case jump(Int)
  case assert(Assertion)
  case match
}

/// The states of the automaton that are active, each once, in the order they were reached.
private struct Threads {
  private var dense: [Int]
  private var sparse: [Int]
  private var count = 0
  /// The ones that read a character.
  var waiting: [Int] = []

  init(capacity: Int) {
    dense = Array(repeating: 0, count: max(capacity, 1))
    sparse = Array(repeating: 0, count: max(capacity, 1))
  }

  mutating func insert(_ pc: Int) -> Bool {
    let index = sparse[pc]
    if index < count, dense[index] == pc { return false }
    sparse[pc] = count
    dense[count] = pc
    count += 1
    return true
  }

  mutating func clear() {
    count = 0
    waiting.removeAll(keepingCapacity: true)
  }
}

/// The characters of a class such as `[a-z\d]`.
struct ScalarSet: Sendable, Hashable {
  enum Shorthand: Sendable, Hashable {
    case digit, notDigit, word, notWord, space, notSpace
  }

  var ranges: [ClosedRange<UInt32>] = []
  var shorthands: [Shorthand] = []

  func contains(_ scalar: Unicode.Scalar) -> Bool {
    for range in ranges where range.contains(scalar.value) { return true }
    for shorthand in shorthands {
      let isIn: Bool =
        switch shorthand {
        case .digit: Self.isDigit(scalar)
        case .notDigit: !Self.isDigit(scalar)
        case .word: Self.isWord(scalar)
        case .notWord: !Self.isWord(scalar)
        case .space: scalar.properties.isWhitespace
        case .notSpace: !scalar.properties.isWhitespace
        }
      if isIn { return true }
    }
    return false
  }

  static func isDigit(_ scalar: Unicode.Scalar) -> Bool {
    scalar.isASCII ? (0x30...0x39).contains(scalar.value) : scalar.properties.numericType == .decimal
  }

  static func isWord(_ scalar: Unicode.Scalar) -> Bool {
    if scalar.isASCII {
      let value = scalar.value
      return (0x30...0x39).contains(value) || (0x41...0x5A).contains(value) || (0x61...0x7A).contains(value) || value == 0x5F
    }
    let properties = scalar.properties
    if properties.isAlphabetic || properties.numericType == .decimal { return true }
    switch properties.generalCategory {
    case .nonspacingMark, .spacingMark, .enclosingMark, .connectorPunctuation: return true
    default: return false
    }
  }

  static func lower(_ scalar: Unicode.Scalar) -> Unicode.Scalar {
    if scalar.isASCII { return (0x41...0x5A).contains(scalar.value) ? Unicode.Scalar(UInt8(scalar.value + 0x20)) : scalar }
    let mapped = scalar.properties.lowercaseMapping.unicodeScalars
    return mapped.count == 1 ? mapped.first ?? scalar : scalar
  }

  static func upper(_ scalar: Unicode.Scalar) -> Unicode.Scalar {
    if scalar.isASCII { return (0x61...0x7A).contains(scalar.value) ? Unicode.Scalar(UInt8(scalar.value - 0x20)) : scalar }
    let mapped = scalar.properties.uppercaseMapping.unicodeScalars
    return mapped.count == 1 ? mapped.first ?? scalar : scalar
  }
}

private indirect enum PatternNode {
  case empty
  case literal(Unicode.Scalar)
  case any
  case set(ScalarSet, negated: Bool)
  case assertion(Assertion)
  case concatenation([PatternNode])
  case alternation([PatternNode])
  case repetition(PatternNode, min: Int, max: Int?)
}

/// Reads a pattern into a tree, refusing what can't be matched without going back.
private struct PatternParser {
  let s: [Unicode.Scalar]
  var i = 0
  var depth = 0
  var isCaseSensitive = false

  init(_ scalars: [Unicode.Scalar]) { s = scalars }

  var peek: Unicode.Scalar? { i < s.count ? s[i] : nil }
  func at(_ index: Int) -> Unicode.Scalar? { index < s.count ? s[index] : nil }
  var here: TitlePattern.Problem { .invalid(at: min(i, s.count - 1) + 1) }

  mutating func parse() throws(TitlePattern.Problem) -> PatternNode {
    let tree = try alternation()
    // Only a ")" without its "(" stops before the end.
    guard i == s.count else { throw here }
    return tree
  }

  mutating func alternation() throws(TitlePattern.Problem) -> PatternNode {
    depth += 1
    defer { depth -= 1 }
    guard depth <= 64 else { throw .tooComplex }
    var branches = [try concatenation()]
    while peek == "|" {
      i += 1
      branches.append(try concatenation())
    }
    return branches.count == 1 ? branches[0] : .alternation(branches)
  }

  mutating func concatenation() throws(TitlePattern.Problem) -> PatternNode {
    var items: [PatternNode] = []
    while let next = peek, next != "|", next != ")" {
      let item = try quantified(try atom())
      items.append(item)
    }
    switch items.count {
    case 0: return .empty
    case 1: return items[0]
    default: return .concatenation(items)
    }
  }

  mutating func quantified(_ atom: PatternNode) throws(TitlePattern.Problem) -> PatternNode {
    var node = atom
    while let next = peek {
      var least = 0, most: Int?
      switch next {
      case "*": i += 1
      case "+":
        i += 1
        least = 1
      case "?":
        i += 1
        most = 1
      case "{":
        guard let braces = braces(at: i) else { return node }
        i = braces.end
        least = braces.least
        most = braces.most
      default: return node
      }
      // Lazy ones match the same titles. Possessive ones don't, and need going back to be told apart.
      if peek == "?" {
        i += 1
      } else if peek == "+" {
        throw .notSupported("\(String(next))+")
      }
      if case .assertion = node { throw .invalid(at: i) }
      guard least <= TitlePattern.maximumRepeat, (most ?? 0) <= TitlePattern.maximumRepeat, least <= (most ?? least) else { throw .tooComplex }
      node = .repetition(node, min: least, max: most)
    }
    return node
  }

  /// `{3}`, `{2,}`, `{2,5}` and `{,5}`; anything else is the character "{".
  func braces(at start: Int) -> (least: Int, most: Int?, end: Int)? {
    var j = start + 1
    func number() -> Int? {
      var value = 0, digits = 0
      while let scalar = at(j), (0x30...0x39).contains(scalar.value) {
        guard digits < 5 else { return nil }
        value = value * 10 + Int(scalar.value - 0x30)
        digits += 1
        j += 1
      }
      return digits > 0 ? value : nil
    }
    let least = number()
    if at(j) == "}" {
      guard let least else { return nil }
      return (least, least, j + 1)
    }
    guard at(j) == "," else { return nil }
    j += 1
    let most = number()
    guard at(j) == "}", least != nil || most != nil else { return nil }
    return (least ?? 0, most, j + 1)
  }

  mutating func atom() throws(TitlePattern.Problem) -> PatternNode {
    guard let next = peek else { throw here }
    switch next {
    case "(": return try group()
    case "[": return try characterClass()
    case ".":
      i += 1
      return .any
    case "^":
      i += 1
      return .assertion(.start)
    case "$":
      i += 1
      return .assertion(.end)
    case "\\": return try escape()
    case "*", "+", "?": throw here
    case "{":
      if braces(at: i) != nil { throw here }
      i += 1
      return .literal(next)
    default:
      i += 1
      return .literal(next)
    }
  }

  mutating func group() throws(TitlePattern.Problem) -> PatternNode {
    i += 1
    if peek == "?" {
      i += 1
      guard let kind = peek else { throw here }
      switch kind {
      case ":": i += 1
      case "=", "!": throw .lookaround
      case "<", "'":
        if kind == "<", let after = at(i + 1), after == "=" || after == "!" { throw .lookaround }
        try skipName(until: kind == "<" ? ">" : "'")
      case "P":
        i += 1
        guard peek == "<" else { throw peek == "=" ? .backReference : .notSupported("(?P") }
        try skipName(until: ">")
      case "#":
        // A comment.
        while let scalar = peek, scalar != ")" { i += 1 }
        guard peek == ")" else { throw here }
        i += 1
        return .empty
      default:
        // Flags: (?i), (?-i), (?i:…). Only "i" changes anything for a title of one line.
        var isOn = true, isGroup = false, isClosed = false
        while let flag = peek {
          i += 1
          if flag == ")" {
            isClosed = true
            break
          }
          if flag == ":" {
            isGroup = true
            break
          }
          switch flag {
          case "-": isOn = false
          case "i": isCaseSensitive = !isOn
          case "s", "m", "u", "U": break
          default: throw .notSupported("(?\(String(flag))")
          }
        }
        if isClosed { return .empty }
        guard isGroup else { throw here }
      }
    }
    let inner = try alternation()
    guard peek == ")" else { throw here }
    i += 1
    return inner
  }

  mutating func skipName(until end: Unicode.Scalar) throws(TitlePattern.Problem) {
    i += 1
    let start = i
    while let scalar = peek, scalar != end {
      guard scalar.properties.isAlphabetic || ScalarSet.isDigit(scalar) || scalar == "_" else { throw here }
      i += 1
    }
    guard peek == end, i > start else { throw here }
    i += 1
  }

  mutating func escape() throws(TitlePattern.Problem) -> PatternNode {
    i += 1
    guard let kind = peek else { throw here }
    i += 1
    switch kind {
    case "d": return .set(ScalarSet(shorthands: [.digit]), negated: false)
    case "D": return .set(ScalarSet(shorthands: [.digit]), negated: true)
    case "w": return .set(ScalarSet(shorthands: [.word]), negated: false)
    case "W": return .set(ScalarSet(shorthands: [.word]), negated: true)
    case "s": return .set(ScalarSet(shorthands: [.space]), negated: false)
    case "S": return .set(ScalarSet(shorthands: [.space]), negated: true)
    case "b": return .assertion(.wordBoundary)
    case "B": return .assertion(.notWordBoundary)
    case "A": return .assertion(.start)
    case "z", "Z": return .assertion(.end)
    case "Q":
      // Everything up to \E as it is.
      var items: [PatternNode] = []
      while let scalar = peek, !(scalar == "\\" && at(i + 1) == "E") {
        items.append(.literal(scalar))
        i += 1
      }
      if peek == "\\" { i += 2 }
      return items.count == 1 ? items[0] : .concatenation(items)
    case "1", "2", "3", "4", "5", "6", "7", "8", "9", "k", "g": throw .backReference
    default:
      i -= 1
      return .literal(try escapedScalar())
    }
  }

  /// The one character that an escape stands for, with `i` after it.
  mutating func escapedScalar() throws(TitlePattern.Problem) -> Unicode.Scalar {
    guard let kind = peek else { throw here }
    i += 1
    switch kind {
    case "t": return "\t"
    case "n": return "\n"
    case "r": return "\r"
    case "f": return "\u{0C}"
    case "v": return "\u{0B}"
    case "e": return "\u{1B}"
    case "a": return "\u{07}"
    case "0": return "\u{00}"
    case "x", "u":
      var digits = ""
      if peek == "{" {
        i += 1
        while let scalar = peek, scalar != "}", digits.count <= 8 {
          digits.unicodeScalars.append(scalar)
          i += 1
        }
        guard peek == "}" else { throw here }
        i += 1
      } else {
        for _ in 0..<(kind == "x" ? 2 : 4) {
          guard let scalar = peek else { throw here }
          digits.unicodeScalars.append(scalar)
          i += 1
        }
      }
      guard let value = UInt32(digits, radix: 16), let scalar = Unicode.Scalar(value) else { throw here }
      return scalar
    case "p", "P": throw .notSupported("\\\(String(kind))")
    default:
      // Letters and digits that aren't known would mean something else elsewhere.
      if kind.isASCII, kind != "_", ScalarSet.isWord(kind) { throw .invalid(at: i - 1) }
      return kind
    }
  }

  mutating func characterClass() throws(TitlePattern.Problem) -> PatternNode {
    i += 1
    var negated = false
    if peek == "^" {
      negated = true
      i += 1
    }
    var set = ScalarSet()
    var isFirst = true
    while true {
      guard let next = peek else { throw here }
      if next == "]", !isFirst {
        i += 1
        break
      }
      isFirst = false
      if next == "[", at(i + 1) == ":" { throw .notSupported("[:") }
      let low: Unicode.Scalar
      if next == "\\" {
        i += 1
        if let kind = peek, let shorthand = Self.shorthand(kind) {
          set.shorthands.append(shorthand)
          i += 1
          continue
        }
        // In a class, \b is a backspace.
        if peek == "b" {
          i += 1
          low = "\u{08}"
        } else {
          low = try escapedScalar()
        }
      } else {
        i += 1
        low = next
      }
      if peek == "-", let after = at(i + 1), after != "]" {
        i += 1
        let high: Unicode.Scalar
        if after == "\\" {
          i += 1
          high = try escapedScalar()
        } else {
          i += 1
          high = after
        }
        guard low.value <= high.value else { throw .invalid(at: i) }
        set.ranges.append(low.value...high.value)
      } else {
        set.ranges.append(low.value...low.value)
      }
      guard set.ranges.count + set.shorthands.count <= 1_000 else { throw .tooComplex }
    }
    return .set(set, negated: negated)
  }

  static func shorthand(_ kind: Unicode.Scalar) -> ScalarSet.Shorthand? {
    switch kind {
    case "d": .digit
    case "D": .notDigit
    case "w": .word
    case "W": .notWord
    case "s": .space
    case "S": .notSpace
    default: nil
    }
  }
}

/// Turns the tree into the automaton's states.
private struct PatternCompiler {
  let isCaseSensitive: Bool
  var program: [Instruction] = []
  var sets: [ScalarSet] = []
  /// Parts of the tree emitted so far. What repeats nothing, as `(?:(?:){1000}){1000}` does, adds no states, and would
  /// otherwise keep this busy for hours.
  var visits = 0

  mutating func emit(_ node: PatternNode) throws(TitlePattern.Problem) {
    visits += 1
    guard program.count < TitlePattern.maximumProgram, visits <= 4 * TitlePattern.maximumProgram else { throw .tooComplex }
    switch node {
    case .empty: break
    case .literal(let scalar): program.append(.scalar(isCaseSensitive ? scalar : ScalarSet.lower(scalar)))
    case .any: program.append(.any)
    case .set(let set, let negated):
      sets.append(set)
      program.append(.set(sets.count - 1, negated: negated))
    case .assertion(let assertion): program.append(.assert(assertion))
    case .concatenation(let items): for item in items { try emit(item) }
    case .alternation(let branches):
      var jumps: [Int] = []
      for (index, branch) in branches.enumerated() {
        guard index < branches.count - 1 else {
          try emit(branch)
          break
        }
        let split = program.count
        program.append(.split(split + 1, split + 1))
        try emit(branch)
        jumps.append(program.count)
        program.append(.jump(0))
        program[split] = .split(split + 1, program.count)
      }
      for jump in jumps { program[jump] = .jump(program.count) }
    case .repetition(let item, let least, let most):
      for _ in 0..<least { try emit(item) }
      if let most {
        var splits: [Int] = []
        for _ in least..<max(least, most) {
          splits.append(program.count)
          program.append(.split(program.count + 1, program.count + 1))
          try emit(item)
        }
        for split in splits { program[split] = .split(split + 1, program.count) }
      } else {
        let loop = program.count
        program.append(.split(loop + 1, loop + 1))
        try emit(item)
        program.append(.jump(loop))
        program[loop] = .split(loop + 1, program.count)
      }
    }
    guard program.count <= TitlePattern.maximumProgram else { throw .tooComplex }
  }
}
