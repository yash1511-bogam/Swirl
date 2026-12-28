import XCTest

/// Reads where things are, checks them against each other, and writes them to `build/screens/ios/measures.txt`.
@MainActor
struct Measures {
  let app: XCUIApplication
  /// Where this is, such as "ipad-portrait-transfers".
  let place: String
  private static let file = URL(filePath: #filePath).deletingLastPathComponent().appending(path: "../../build/screens/ios/measures.txt").standardized

  /// One element's frame, or nil if it isn't there.
  func frame(_ name: String, _ element: XCUIElement) -> CGRect? {
    guard element.exists else { return nil }
    return note(name, element.frame)
  }

  private func note(_ name: String, _ frame: CGRect) -> CGRect {
    let line = "\(place)\t\(name)\t" + [frame.minX, frame.minY, frame.width, frame.height].map { String(format: "%.1f", $0) }.joined(separator: "\t") + "\n"
    if let file = try? FileHandle(forWritingTo: Self.file) {
      file.seekToEndOfFile()
      file.write(Data(line.utf8))
      try? file.close()
    } else {
      try? FileManager.default.createDirectory(at: Self.file.deletingLastPathComponent(), withIntermediateDirectories: true)
      try? line.write(to: Self.file, atomically: true, encoding: .utf8)
    }
    return frame
  }

  var overview: XCUIElement { app.descendants(matching: .any).matching(identifier: "overview").firstMatch }
  var add: XCUIElement { app.descendants(matching: .any).matching(NSPredicate(format: "label == 'Add Transfer'")).firstMatch }
  var card: XCUIElement { app.buttons.matching(NSPredicate(format: "label BEGINSWITH 'Ubuntu'")).firstMatch }

  /// Everything in the row is as high, on one line, and 8 points or more from its neighbours.
  func checkRow(_ all: [CGRect], file: StaticString = #filePath, line: UInt = #line) {
    let row = all.sorted { $0.minX < $1.minX }
    for (index, one) in row.enumerated() {
      XCTAssertEqual(one.height, 52, accuracy: 0.6, "Another height: \(place) \(one)", file: file, line: line)
      XCTAssertEqual(one.midY, row[0].midY, accuracy: 0.6, "Not on one line: \(place) \(one)", file: file, line: line)
      if index > 0 { XCTAssertGreaterThanOrEqual(one.minX - row[index - 1].maxX, 7.4, "Too close: \(place) \(one)", file: file, line: line) }
    }
  }

  /// Cards of a kind are equally large on a page. Beside the fold there are two columns, each as wide as its side.
  /// - Parameter isList: Below each other, only as high as what's in them.
  func checkCards(isList: Bool = false, file: StaticString = #filePath, line: UInt = #line) {
    for kind in ["card", "storage", "connection"] {
      let cards = app.descendants(matching: .any).matching(identifier: kind).allElementsBoundByIndex.prefix(12).map(\.frame).filter { $0.width > 0 && $0.height > 0 }
      for (index, card) in cards.enumerated() {
        _ = note("\(kind) \(index)", card)
        if !isList { XCTAssertEqual(card.height, cards[0].height, accuracy: 0.6, "A \(kind) has another height: \(place) \(card)", file: file, line: line) }
        let above = cards.first { abs($0.minX - card.minX) < 1 } ?? card
        XCTAssertEqual(card.width, app.windows.firstMatch.exists && isFolded ? above.width : cards[0].width, accuracy: 0.6, "A \(kind) has another width: \(place) \(card)", file: file, line: line)
      }
    }
  }

  /// Title, search field, cards and the row at the bottom all begin on one line and end on one line. With two columns beside a fold, the row
  /// ends with the first of them.
  func checkEdges(title: String, file: StaticString = #filePath, line: UInt = #line) {
    var cards: [CGRect] = []
    for kind in ["card", "storage", "connection"] { cards += app.descendants(matching: .any).matching(identifier: kind).allElementsBoundByIndex.prefix(12).map(\.frame) }
    if title == "Settings" { cards = [app.cells.firstMatch.frame] }
    cards = cards.filter { $0.width > 60 }
    guard let start = cards.map(\.minX).min(), let end = cards.map(\.maxX).max() else { return XCTFail("No cards: \(place)", file: file, line: line) }
    _ = note("cards", CGRect(x: start, y: cards[0].minY, width: end - start, height: cards[0].height))
    let words = app.staticTexts.matching(NSPredicate(format: "label == %@", title)).allElementsBoundByIndex.map(\.frame).filter { $0.height > 30 }
    if let first = words.first {
      _ = note("title", first)
      XCTAssertEqual(first.minX, start, accuracy: 0.6, "The title begins elsewhere than the cards: \(place)", file: file, line: line)
    } else {
      XCTFail("No title: \(place)", file: file, line: line)
    }
    let field = app.searchFields.firstMatch
    if field.exists, field.frame.height > 30, let search = frame("search", field) {
      XCTAssertEqual(search.minX, start, accuracy: 0.6, "The search field begins elsewhere than the cards: \(place)", file: file, line: line)
      XCTAssertEqual(search.maxX, end, accuracy: 0.6, "The search field ends elsewhere than the cards: \(place)", file: file, line: line)
    }
    var row = overview.frame
    if add.exists { row = row.union(add.frame) }
    XCTAssertEqual(row.minX, start, accuracy: 0.6, "The row begins elsewhere than the cards: \(place)", file: file, line: line)
    if add.exists {
      let whole = app.windows.firstMatch.frame, isSplit = isFolded && whole.width > 760
      let column = isSplit ? cards.filter { $0.minX < whole.midX && $0.maxX < whole.midX }.map(\.maxX).max() ?? whole.midX - 24 : end
      XCTAssertEqual(row.maxX, column, accuracy: 0.6, "The row ends elsewhere than the cards: \(place)", file: file, line: line)
    }
  }

  private var isFolded: Bool { place.hasPrefix("duo-open") || place.hasPrefix("duo-half") }

  func same(_ one: CGFloat, _ other: CGFloat, _ message: String, file: StaticString = #filePath, line: UInt = #line) {
    XCTAssertEqual(one, other, accuracy: 0.6, "\(message): \(place)", file: file, line: line)
  }
}
