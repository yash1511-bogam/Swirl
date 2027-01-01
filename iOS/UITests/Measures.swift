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
  /// The tabs, where they're in our row.
  var tabs: XCUIElement { app.descendants(matching: .any).matching(identifier: "tabs").firstMatch }
  var add: XCUIElement { app.descendants(matching: .any).matching(NSPredicate(format: "label == 'Add Transfer'")).firstMatch }
  /// The first card of the list. A file in it has the same name.
  var card: XCUIElement { app.descendants(matching: .any).matching(identifier: "card").firstMatch }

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
      let cards = frames(kind).filter { $0.width > 0 && $0.height > 0 }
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
    settle()
    var cards: [CGRect] = []
    for kind in ["links", "card", "storage", "connection"] { cards += frames(kind) }
    if title == "Settings" { cards = [app.cells.firstMatch.frame] }
    // Not a row of an iPad's sidebar.
    if title == "Settings", UIDevice.current.userInterfaceIdiom == .pad {
      let middle = app.windows.firstMatch.frame.midX
      cards = app.cells.allElementsBoundByIndex.prefix(40).map(\.frame).first { $0.maxX > middle }.map { [$0] } ?? []
    }
    cards = cards.filter { $0.width > 60 }
    guard let start = cards.map(\.minX).min(), let end = cards.map(\.maxX).max() else { return XCTFail("No cards: \(place)", file: file, line: line) }
    // Nothing reaches out of the display or under the strip with the tabs.
    // On an iPad on its side, the tabs are in the sidebar, and no buttons.
    let whole = app.windows.firstMatch.frame, settings = app.buttons["Settings"].firstMatch, tab = settings.exists ? settings.frame : .zero
    let isStrip = settings.exists && !tabs.exists && (tab.minX > whole.width - 90 || tab.maxX < 90), isLeading = tab.midX < whole.midX
    XCTAssertGreaterThanOrEqual(start, isStrip && isLeading ? tab.maxX : 0, "Something begins outside: \(place)", file: file, line: line)
    XCTAssertLessThanOrEqual(end, isStrip && !isLeading ? tab.minX : whole.maxX, "Something ends outside: \(place)", file: file, line: line)
    _ = note("cards", CGRect(x: start, y: cards[0].minY, width: end - start, height: cards[0].height))
    // The system draws the title, a little further in than the cards. It has to be there, whole, and inside.
    if let first = titles(title).first {
      _ = note("title", first)
      let needs = (title as NSString).size(withAttributes: [.font: UIFont.systemFont(ofSize: first.height < 37 ? 28 : 34, weight: .bold)]).width
      // Beside a button with words, the system draws it up to a quarter smaller rather than cutting it off.
      XCTAssertGreaterThan(first.width, needs * 0.74, "The title is cut: \(place)", file: file, line: line)
      XCTAssertGreaterThanOrEqual(first.minX, isStrip && isLeading ? tab.maxX : 0, "The title begins outside: \(place)", file: file, line: line)
      XCTAssertLessThanOrEqual(first.maxX, isStrip && !isLeading ? tab.minX : whole.maxX, "The title ends outside: \(place)", file: file, line: line)
    } else {
      XCTFail("No title: \(place)", file: file, line: line)
    }
    let field = app.searchFields.firstMatch
    if field.exists, field.frame.height > 30, let search = frame("search", field) {
      // Beside the camera, the field begins where the title does.
      let besideCamera = titles(title).first.map(\.minX).flatMap { $0 > start + 40 && abs($0 - search.minX) < 0.6 ? $0 : nil }
      XCTAssertEqual(search.minX, besideCamera ?? start, accuracy: 0.6, "The search field begins elsewhere than the cards: \(place)", file: file, line: line)
      // Half open like a book, it doesn't run across the bend.
      let edge = place.contains("half-book") ? cards.filter { $0.maxX < whole.midX }.map(\.maxX).max() ?? end : end
      // Beside an open transfer, iOS 27.3 keeps room in this page's bar for the strip with the tabs, which is at the other end of the display. An app can't change that.
      if place.contains("half-book-transfers") {
        let known = XCTExpectedFailure.Options()
        known.isStrict = false
        XCTExpectFailure("iOS keeps room for a strip that isn't there", options: known) { XCTAssertEqual(search.maxX, edge, accuracy: 0.6, file: file, line: line) }
      } else {
        XCTAssertEqual(search.maxX, edge, accuracy: 0.6, "The search field ends elsewhere than the cards: \(place)", file: file, line: line)
      }
    }
    var row = overview.frame
    for other in [add, tabs] where other.exists { row = row.union(other.frame) }
    XCTAssertEqual(row.minX, start, accuracy: 0.6, "The row begins elsewhere than the cards: \(place)", file: file, line: line)
    if add.exists {
      let isSplit = isFolded && whole.width > 760
      let column = isSplit ? cards.filter { $0.minX < whole.midX && $0.maxX < whole.midX }.map(\.maxX).max() ?? whole.midX - 24 : end
      XCTAssertEqual(row.maxX, column, accuracy: 0.6, "The row ends elsewhere than the cards: \(place)", file: file, line: line)
    }
  }

  /// Where all of a kind are, at one moment: asked for one by one, some could be gone meanwhile.
  private func frames(_ kind: String) -> [CGRect] {
    func all(in one: any XCUIElementSnapshot) -> [CGRect] { (one.identifier == kind ? [one.frame] : []) + one.children.flatMap(all) }
    do { return try Array(all(in: app.snapshot()).prefix(12)) } catch {
      XCTFail("No snapshot: \(place): \(error.localizedDescription)")
      return []
    }
  }

  /// Waits until the cards don't move any more, which takes a while after the display changed.
  private func settle() {
    var before: [CGRect] = []
    for _ in 0..<6 {
      let now = frames("card") + frames("storage")
      if now == before { return }
      before = now
      usleep(700_000)
    }
  }

  private var isFolded: Bool { place.hasPrefix("duo-open") || place.hasPrefix("duo-half") }

  /// Where a page's large title is, in its bar.
  func titles(_ title: String) -> [CGRect] {
    app.navigationBars.staticTexts.matching(NSPredicate(format: "label == %@", title)).allElementsBoundByIndex.map(\.frame).filter { $0.height > 30 }
  }

  func same(_ one: CGFloat, _ other: CGFloat, _ message: String, file: StaticString = #filePath, line: UInt = #line) {
    XCTAssertEqual(one, other, accuracy: 0.6, "\(message): \(place)", file: file, line: line)
  }
}
