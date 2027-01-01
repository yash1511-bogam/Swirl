import Foundation

/// A value from a Python pickle, as far as Swirl reads them. Tuples and sets are lists here.
indirect enum PickleValue: Sendable, Equatable {
  case none
  case bool(Bool)
  case int(Int64)
  case float(Double)
  case string(String)
  case bytes(Data)
  case list([PickleValue])
  case dict([PickleEntry])
  /// An instance of one of the classes that are allowed, by its full name, with what was put into it.
  case object(String, PickleValue)

  /// Python 2 kept text as bytes, which Deluge wrote in UTF-8.
  var text: String? {
    switch self {
    case .string(let text): text
    case .bytes(let data): String(data: data, encoding: .utf8) ?? String(data: data, encoding: .isoLatin1)
    default: nil
    }
  }

  var number: Double? {
    switch self {
    case .int(let value): Double(value)
    case .float(let value): value.isFinite ? value : nil
    case .bool(let value): value ? 1 : 0
    default: nil
    }
  }

  var integer: Int64? {
    switch self {
    case .int(let value): value
    case .bool(let value): value ? 1 : 0
    case .float(let value) where value.isFinite && abs(value) < 9e18: Int64(value)
    default: nil
    }
  }

  var flag: Bool? {
    switch self {
    case .bool(let value): value
    case .int(let value): value != 0
    default: nil
    }
  }

  var items: [PickleValue]? { if case .list(let items) = self { items } else { nil } }

  /// Python 2's text, which was bytes.
  var isBytes: Bool { if case .bytes = self { true } else { false } }

  /// A dictionary's value by its text key, also of an object's state.
  subscript(key: String) -> PickleValue? {
    switch self {
    case .dict(let entries): entries.first { $0.key.text == key }?.value
    case .object(_, let state): state[key]
    default: nil
    }
  }
}

struct PickleEntry: Sendable, Equatable {
  var key: PickleValue
  var value: PickleValue
}

enum PickleError: Error, Equatable {
  case damaged
  /// It names something that isn't one of Deluge's own classes or a plain value, which would run code in Python.
  case forbidden(String)
  case tooLarge
}

/// Reads a Python pickle without running anything, the way Deluge saves its list of transfers: protocol 0 for Deluge 1.3,
/// which ran on Python 2, and protocol 2 for Deluge 2, with the few opcodes of later protocols that a newer Python might use.
///
/// Only Deluge's two classes for its state are made, as objects with what's put into them, and the few functions Python
/// needs to write bytes, sets and new-style objects. Anything else, such as a persistent ID, an extension or another class,
/// is refused. Every length is checked against what's left, and there are limits on how many values there are, how
/// deeply they nest, and how many they become when shared ones are counted every time.
struct PickleReader {
  struct Limits: Sendable {
    var values = 4_000_000
    var depth = 64
    var memo = 1_000_000
    var line = 1 << 20
  }

  static let classes: Set<String> = ["deluge.core.torrentmanager.TorrentManagerState", "deluge.core.torrentmanager.TorrentState"]
  static let functions: Set<String> = [
    "copy_reg._reconstructor", "copyreg._reconstructor", "_codecs.encode", "__builtin__.set", "builtins.set", "__builtin__.frozenset",
    "builtins.frozenset", "__builtin__.bytes", "builtins.bytes", "collections.OrderedDict", "__builtin__.object", "builtins.object",
  ]

  private enum Node {
    case none, bool(Bool), int(Int64), float(Double), string(String), bytes(Data)
    /// By its place in `lists`, so that appending doesn't copy it.
    case list(Int)
    case tuple([Int])
    case dict(Int)
    case global(String)
    /// The class's name, and its place in `states`.
    case object(String, Int)
  }

  private let bytes: [UInt8]
  private let limits: Limits
  private var position = 0
  private var nodes: [Node] = []
  private var lists: [[Int]] = []
  private var dicts: [[(key: Int, value: Int)]] = []
  private var states: [Int?] = []
  private var stack: [Int] = []
  private var marks: [Int] = []
  private var memo: [Int: Int] = [:]
  private var produced = 0
  private var copied = 0

  static func read(_ data: Data, limits: Limits = Limits()) throws -> PickleValue {
    var reader = PickleReader(bytes: [UInt8](data), limits: limits)
    let root = try reader.run()
    return try reader.value(root, depth: 0)
  }

  private init(bytes: [UInt8], limits: Limits) {
    self.bytes = bytes
    self.limits = limits
  }

  // MARK: Reading

  private mutating func byte() throws -> UInt8 {
    guard position < bytes.count else { throw PickleError.damaged }
    defer { position += 1 }
    return bytes[position]
  }

  private mutating func take(_ count: Int) throws -> ArraySlice<UInt8> {
    guard count >= 0, count <= bytes.count - position else { throw PickleError.damaged }
    defer { position += count }
    return bytes[position..<position + count]
  }

  private mutating func little(_ count: Int) throws -> UInt64 {
    try take(count).reversed().reduce(UInt64(0)) { $0 << 8 | UInt64($1) }
  }

  /// A length that has to fit in what's left.
  private mutating func length(_ count: Int) throws -> Int {
    let value = try little(count)
    guard value <= UInt64(bytes.count - position) else { throw PickleError.damaged }
    return Int(value)
  }

  private mutating func line() throws -> [UInt8] {
    var result: [UInt8] = []
    while true {
      let next = try byte()
      if next == 0x0A { return result }
      result.append(next)
      guard result.count <= limits.line else { throw PickleError.tooLarge }
    }
  }

  private mutating func textLine() throws -> String {
    guard let text = String(bytes: try line(), encoding: .utf8) else { throw PickleError.damaged }
    return text.hasSuffix("\r") ? String(text.dropLast()) : text
  }

  // MARK: The machine

  private mutating func add(_ node: Node) throws -> Int {
    guard nodes.count < limits.values else { throw PickleError.tooLarge }
    nodes.append(node)
    return nodes.count - 1
  }

  private mutating func push(_ node: Node) throws { push(try add(node)) }

  private mutating func push(_ ref: Int) {
    stack.append(ref)
  }

  private mutating func pop() throws -> Int {
    guard let top = stack.last, stack.count > (marks.last ?? 0) || marks.isEmpty else { throw PickleError.damaged }
    stack.removeLast()
    return top
  }

  private mutating func top() throws -> Int {
    guard let top = stack.last, stack.count > (marks.last ?? 0) || marks.isEmpty else { throw PickleError.damaged }
    return top
  }

  /// Everything since the last mark, which goes.
  private mutating func popMark() throws -> [Int] {
    guard let mark = marks.popLast(), mark <= stack.count else { throw PickleError.damaged }
    defer { stack.removeSubrange(mark...) }
    return Array(stack[mark...])
  }

  private mutating func remember(_ index: Int) throws {
    guard index >= 0, index < 10_000_000, memo.count < limits.memo || memo[index] != nil else { throw PickleError.tooLarge }
    memo[index] = try top()
  }

  private func recall(_ index: Int) throws -> Int {
    guard let ref = memo[index] else { throw PickleError.damaged }
    return ref
  }

  private mutating func global(_ module: String, _ name: String) throws -> Node {
    let full = "\(module).\(name)"
    guard Self.classes.contains(full) || Self.functions.contains(full) else { throw PickleError.forbidden(full) }
    return .global(full)
  }

  private mutating func instance(of ref: Int) throws -> Node {
    guard case .global(let name) = nodes[ref], Self.classes.contains(name) else { throw PickleError.forbidden(describe(ref)) }
    states.append(nil)
    return .object(name, states.count - 1)
  }

  private func describe(_ ref: Int) -> String {
    if case .global(let name) = nodes[ref] { return name }
    return "?"
  }

  private func elements(_ ref: Int) throws -> [Int] {
    switch nodes[ref] {
    case .tuple(let items): items
    case .list(let index): lists[index]
    default: throw PickleError.damaged
    }
  }

  private mutating func run() throws -> Int {
    while true {
      let code = try byte()
      switch code {
      case 0x28: marks.append(stack.count)  // ( MARK
      case 0x2E: return try pop()  // . STOP
      case 0x30:  // 0 POP
        if let mark = marks.last, mark == stack.count { marks.removeLast() } else { _ = try pop() }
      case 0x32: push(try top())  // 2 DUP
      case 0x31: _ = try popMark()  // 1 POP_MARK
      case 0x80:  // PROTO
        guard try byte() <= 5 else { throw PickleError.damaged }
      case 0x95: _ = try little(8)  // FRAME
      case 0x4E: try push(.none)  // N
      case 0x88: try push(.bool(true))
      case 0x89: try push(.bool(false))
      case 0x49:  // I INT, also the booleans of protocol 0
        let text = try textLine()
        switch text {
        case "01": try push(.bool(true))
        case "00": try push(.bool(false))
        default:
          guard let value = Int64(text) else { throw PickleError.damaged }
          try push(.int(value))
        }
      case 0x4C:  // L LONG
        var text = try textLine()
        if text.hasSuffix("L") { text.removeLast() }
        guard let value = Int64(text) else { throw PickleError.damaged }
        try push(.int(value))
      case 0x4A: try push(.int(Int64(Int32(truncatingIfNeeded: UInt32(try little(4))))))  // J BININT
      case 0x4B: try push(.int(Int64(try byte())))  // K BININT1
      case 0x4D: try push(.int(Int64(try little(2))))  // M BININT2
      case 0x8A, 0x8B:  // LONG1, LONG4: little-endian two's complement
        let count: Int
        if code == 0x8A { count = Int(try byte()) } else { count = try length(4) }
        guard count <= 8 else { throw PickleError.tooLarge }
        let raw = try take(count)
        var value = raw.reversed().reduce(UInt64(0)) { $0 << 8 | UInt64($1) }
        if count > 0, count < 8, let last = raw.last, last & 0x80 != 0 { value |= ~UInt64(0) << UInt64(count * 8) }
        try push(.int(Int64(bitPattern: value)))
      case 0x46:  // F FLOAT
        guard let value = Double(try textLine()) else { throw PickleError.damaged }
        try push(.float(value))
      case 0x47: try push(.float(Double(bitPattern: try take(8).reduce(UInt64(0)) { $0 << 8 | UInt64($1) })))  // G BINFLOAT
      case 0x53: try push(.bytes(try Self.quoted(try line())))  // S STRING
      case 0x54:  // T BINSTRING, a signed length
        let count = try little(4)
        guard count < 0x8000_0000, count <= UInt64(bytes.count - position) else { throw PickleError.damaged }
        try push(.bytes(Data(try take(Int(count)))))
      case 0x55: try push(.bytes(Data(try take(Int(try byte())))))  // U SHORT_BINSTRING
      case 0x42: try push(.bytes(Data(try take(try length(4)))))  // B BINBYTES
      case 0x43: try push(.bytes(Data(try take(Int(try byte())))))  // C SHORT_BINBYTES
      case 0x8E: try push(.bytes(Data(try take(try length(8)))))  // BINBYTES8
      case 0x56: try push(.string(try Self.rawUnicode(try line())))  // V UNICODE
      case 0x58, 0x8C, 0x8D:  // BINUNICODE, SHORT_BINUNICODE, BINUNICODE8
        let count: Int
        if code == 0x8C { count = Int(try byte()) } else { count = try length(code == 0x58 ? 4 : 8) }
        guard let text = String(bytes: try take(count), encoding: .utf8) else { throw PickleError.damaged }
        try push(.string(text))
      case 0x5D:  // ] EMPTY_LIST
        lists.append([])
        try push(.list(lists.count - 1))
      case 0x8F:  // EMPTY_SET
        lists.append([])
        try push(.list(lists.count - 1))
      case 0x7D:  // } EMPTY_DICT
        dicts.append([])
        try push(.dict(dicts.count - 1))
      case 0x29: try push(.tuple([]))  // ) EMPTY_TUPLE
      case 0x6C:  // l LIST
        lists.append(try popMark())
        try push(.list(lists.count - 1))
      case 0x91:  // FROZENSET
        lists.append(try popMark())
        try push(.list(lists.count - 1))
      case 0x74: try push(.tuple(try popMark()))  // t TUPLE
      case 0x85:  // TUPLE1
        let a = try pop()
        try push(.tuple([a]))
      case 0x86:  // TUPLE2
        let b = try pop(), a = try pop()
        try push(.tuple([a, b]))
      case 0x87:  // TUPLE3
        let c = try pop(), b = try pop(), a = try pop()
        try push(.tuple([a, b, c]))
      case 0x64:  // d DICT
        let items = try popMark()
        guard items.count.isMultiple(of: 2) else { throw PickleError.damaged }
        dicts.append(stride(from: 0, to: items.count, by: 2).map { (items[$0], items[$0 + 1]) })
        try push(.dict(dicts.count - 1))
      case 0x61:  // a APPEND
        let value = try pop()
        try append([value], to: try top())
      case 0x65:  // e APPENDS
        let values = try popMark()
        try append(values, to: try top())
      case 0x90:  // ADDITEMS
        let values = try popMark()
        try append(values, to: try top())
      case 0x73:  // s SETITEM
        let value = try pop(), key = try pop()
        try set([(key, value)], in: try top())
      case 0x75:  // u SETITEMS
        let items = try popMark()
        guard items.count.isMultiple(of: 2) else { throw PickleError.damaged }
        try set(stride(from: 0, to: items.count, by: 2).map { (items[$0], items[$0 + 1]) }, in: try top())
      case 0x67: push(try recall(Int(try textLine()) ?? -1))  // g GET
      case 0x68: push(try recall(Int(try byte())))  // h BINGET
      case 0x6A: push(try recall(Int(try little(4))))  // j LONG_BINGET
      case 0x70:  // p PUT
        guard let index = Int(try textLine()) else { throw PickleError.damaged }
        try remember(index)
      case 0x71: try remember(Int(try byte()))  // q BINPUT
      case 0x72: try remember(Int(try little(4)))  // r LONG_BINPUT
      case 0x94: try remember(memo.count)  // MEMOIZE
      case 0x63:  // c GLOBAL
        let module = try textLine(), name = try textLine()
        try push(try global(module, name))
      case 0x93:  // STACK_GLOBAL
        let name = try pop(), module = try pop()
        guard case .string(let nameText) = nodes[name], case .string(let moduleText) = nodes[module] else { throw PickleError.damaged }
        try push(try global(moduleText, nameText))
      case 0x69:  // i INST, a class of protocol 0 with its arguments since the mark
        let module = try textLine(), name = try textLine()
        _ = try popMark()
        let cls = try add(try global(module, name))
        try push(try instance(of: cls))
      case 0x6F:  // o OBJ
        let items = try popMark()
        guard let cls = items.first else { throw PickleError.damaged }
        try push(try instance(of: cls))
      case 0x81:  // NEWOBJ
        _ = try pop()
        let cls = try pop()
        try push(try instance(of: cls))
      case 0x92:  // NEWOBJ_EX
        _ = try pop()
        _ = try pop()
        let cls = try pop()
        try push(try instance(of: cls))
      case 0x52:  // R REDUCE
        let arguments = try pop(), callable = try pop()
        try push(try reduce(callable, arguments))
      case 0x62:  // b BUILD
        let state = try pop()
        guard case .object(_, let slot) = nodes[try top()] else { throw PickleError.damaged }
        // A state of (__dict__, slots) only has its first part here.
        if case .tuple(let parts) = nodes[state], let first = parts.first { states[slot] = first } else { states[slot] = state }
      default:
        // Persistent IDs, extensions and out-of-band buffers would ask Python for something.
        throw PickleError.forbidden("opcode \(String(code, radix: 16))")
      }
      guard stack.count <= limits.values, marks.count <= 100_000 else { throw PickleError.tooLarge }
    }
  }

  private mutating func append(_ values: [Int], to ref: Int) throws {
    guard case .list(let index) = nodes[ref] else { throw PickleError.damaged }
    guard lists[index].count + values.count <= limits.values else { throw PickleError.tooLarge }
    lists[index].append(contentsOf: values)
  }

  private mutating func set(_ pairs: [(Int, Int)], in ref: Int) throws {
    guard case .dict(let index) = nodes[ref] else { throw PickleError.damaged }
    guard dicts[index].count + pairs.count <= limits.values else { throw PickleError.tooLarge }
    dicts[index].append(contentsOf: pairs.map { (key: $0.0, value: $0.1) })
  }

  /// Copies of a list count too, so that a few bytes can not ask for a copy of a huge list again and again.
  private mutating func spend(_ count: Int) throws {
    copied += count
    guard copied <= limits.values else { throw PickleError.tooLarge }
  }

  /// The functions that are allowed: new-style objects, bytes as Python 3 writes them for protocol 2, sets, and ordered
  /// dictionaries.
  private mutating func reduce(_ callable: Int, _ arguments: Int) throws -> Node {
    guard case .global(let name) = nodes[callable], Self.functions.contains(name) else { throw PickleError.forbidden(describe(callable)) }
    let args = try elements(arguments)
    switch name {
    case "copy_reg._reconstructor", "copyreg._reconstructor":
      guard let cls = args.first else { throw PickleError.damaged }
      return try instance(of: cls)
    case "_codecs.encode":
      guard args.count == 2, case .string(let text) = nodes[args[0]], case .string(let encoding) = nodes[args[1]] else { throw PickleError.damaged }
      switch encoding.lowercased() {
      case "latin1", "latin-1", "iso-8859-1", "iso8859-1":
        var data = Data()
        for scalar in text.unicodeScalars {
          guard scalar.value < 256 else { throw PickleError.damaged }
          data.append(UInt8(scalar.value))
        }
        return .bytes(data)
      case "utf-8", "utf8": return .bytes(Data(text.utf8))
      default: throw PickleError.forbidden("\(name)(\(encoding))")
      }
    case "__builtin__.set", "builtins.set", "__builtin__.frozenset", "builtins.frozenset":
      let members = try args.first.map(elements) ?? []
      try spend(members.count)
      lists.append(members)
      return .list(lists.count - 1)
    case "__builtin__.bytes", "builtins.bytes":
      guard args.isEmpty else { throw PickleError.forbidden(name) }
      return .bytes(Data())
    case "collections.OrderedDict":
      var pairs: [(key: Int, value: Int)] = []
      let members = try args.first.map(elements) ?? []
      try spend(members.count)
      for item in members {
        let pair = try elements(item)
        guard pair.count == 2 else { throw PickleError.damaged }
        pairs.append((pair[0], pair[1]))
      }
      dicts.append(pairs)
      return .dict(dicts.count - 1)
    default: throw PickleError.forbidden(name)
    }
  }

  // MARK: Values

  /// What a reference became, counting shared values every time they're met, so that a small file can't make a huge one.
  private mutating func value(_ ref: Int, depth: Int) throws -> PickleValue {
    guard depth <= limits.depth else { throw PickleError.damaged }
    produced += 1
    guard produced <= limits.values else { throw PickleError.tooLarge }
    switch nodes[ref] {
    case .none: return .none
    case .bool(let value): return .bool(value)
    case .int(let value): return .int(value)
    case .float(let value): return .float(value)
    case .string(let value): return .string(value)
    case .bytes(let value): return .bytes(value)
    case .global(let name): return .string(name)
    case .tuple(let items):
      var result: [PickleValue] = []
      for item in items { result.append(try value(item, depth: depth + 1)) }
      return .list(result)
    case .list(let index):
      var result: [PickleValue] = []
      for item in lists[index] { result.append(try value(item, depth: depth + 1)) }
      return .list(result)
    case .dict(let index):
      var result: [PickleEntry] = []
      for pair in dicts[index] {
        let key = try value(pair.key, depth: depth + 1)
        result.append(PickleEntry(key: key, value: try value(pair.value, depth: depth + 1)))
      }
      return .dict(result)
    case .object(let name, let slot):
      guard let state = states[slot] else { return .object(name, .dict([])) }
      return .object(name, try value(state, depth: depth + 1))
    }
  }

  // MARK: Protocol 0's text

  /// Python 2's `repr` of a string: in quotes, with backslash escapes.
  static func quoted(_ line: [UInt8]) throws -> Data {
    var text = line
    if text.last == 0x0D { text.removeLast() }
    guard text.count >= 2, let quote = text.first, quote == 0x27 || quote == 0x22, text.last == quote else { throw PickleError.damaged }
    let inner = text[1..<text.count - 1]
    var result = Data()
    var index = inner.startIndex
    func hex(_ byte: UInt8) -> UInt8? {
      switch byte {
      case 0x30...0x39: byte - 0x30
      case 0x61...0x66: byte - 0x61 + 10
      case 0x41...0x46: byte - 0x41 + 10
      default: nil
      }
    }
    while index < inner.endIndex {
      let byte = inner[index]
      index += 1
      guard byte == 0x5C, index < inner.endIndex else {
        result.append(byte)
        continue
      }
      let escaped = inner[index]
      index += 1
      switch escaped {
      case 0x6E: result.append(0x0A)
      case 0x72: result.append(0x0D)
      case 0x74: result.append(0x09)
      case 0x61: result.append(0x07)
      case 0x62: result.append(0x08)
      case 0x66: result.append(0x0C)
      case 0x76: result.append(0x0B)
      case 0x78:  // \xHH
        guard index + 1 < inner.endIndex, let high = hex(inner[index]), let low = hex(inner[index + 1]) else { throw PickleError.damaged }
        result.append(high << 4 | low)
        index += 2
      case 0x30...0x37:  // up to three octal digits
        var value = Int(escaped - 0x30)
        var digits = 1
        while digits < 3, index < inner.endIndex, (0x30...0x37).contains(inner[index]) {
          value = value * 8 + Int(inner[index] - 0x30)
          index += 1
          digits += 1
        }
        result.append(UInt8(truncatingIfNeeded: value))
      case 0x5C, 0x27, 0x22: result.append(escaped)
      default:
        result.append(0x5C)
        result.append(escaped)
      }
    }
    return result
  }

  /// "raw-unicode-escape": Latin-1 bytes, with \uXXXX and \UXXXXXXXX for everything above.
  static func rawUnicode(_ line: [UInt8]) throws -> String {
    var scalars = String.UnicodeScalarView()
    var index = 0
    var bytes = line
    if bytes.last == 0x0D { bytes.removeLast() }
    while index < bytes.count {
      let byte = bytes[index]
      if byte == 0x5C, index + 1 < bytes.count, bytes[index + 1] == 0x75 || bytes[index + 1] == 0x55 {
        let count = bytes[index + 1] == 0x75 ? 4 : 8
        guard index + 2 + count <= bytes.count, let text = String(bytes: bytes[(index + 2)..<(index + 2 + count)], encoding: .ascii),
          let value = UInt32(text, radix: 16), let scalar = Unicode.Scalar(value)
        else { throw PickleError.damaged }
        scalars.append(scalar)
        index += 2 + count
      } else {
        scalars.append(Unicode.Scalar(byte))
        index += 1
      }
    }
    return String(scalars)
  }
}
