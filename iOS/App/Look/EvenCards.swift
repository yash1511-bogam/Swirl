import SwiftUI

/// Cards beside and below each other are equally high, whatever is in them. For that, all of them keep room for as many lines as the
/// longest text needs.
@MainActor
struct TextRoom {
  let typeSize: DynamicTypeSize
  let style: UIFont.TextStyle
  var weight = UIFont.Weight.semibold

  /// How many lines the longest of some texts needs in this width, up to `most`.
  func lines(for texts: some Sequence<String>, width: CGFloat, most: Int) -> Int {
    guard width > 40 else { return 1 }
    let traits = UITraitCollection(preferredContentSizeCategory: UIContentSizeCategory(typeSize))
    let font = UIFont.systemFont(ofSize: UIFont.preferredFont(forTextStyle: style, compatibleWith: traits).pointSize, weight: weight)
    var longest = 1
    for text in texts {
      let key = Key(text: text, width: Int(width), size: font.pointSize, weight: weight.rawValue)
      let lines = Self.known[key] ?? measure(text, font, width)
      // Lists are drawn again every second, with the same names in them.
      if Self.known.count > 5_000 { Self.known = [:] }
      Self.known[key] = lines
      longest = max(longest, lines)
      if longest >= most { return most }
    }
    return longest
  }

  /// The same for cards that lie in two columns in turn.
  func lines(for texts: [String], in sides: Halves, beside: CGFloat, most: Int) -> Int {
    let (first, second) = (texts.indices.filter { $0.isMultiple(of: 2) }, texts.indices.filter { !$0.isMultiple(of: 2) })
    let one = lines(for: first.map { texts[$0] }, width: sides.leading - beside, most: most)
    return one == most ? one : max(one, lines(for: second.map { texts[$0] }, width: sides.trailing - beside, most: most))
  }

  private struct Key: Hashable {
    let text: String
    let width: Int
    let size: CGFloat, weight: CGFloat
  }
  private static var known: [Key: Int] = [:]

  private func measure(_ text: String, _ font: UIFont, _ width: CGFloat) -> Int {
    let size = CGSize(width: width, height: .greatestFiniteMagnitude)
    let box = (text as NSString).boundingRect(with: size, options: [.usesLineFragmentOrigin, .usesFontLeading], attributes: [.font: font], context: nil)
    return max(Int((box.height / font.lineHeight).rounded()), 1)
  }
}

extension GridItem {
  /// How wide a column of `GridItem(.adaptive(minimum:))` gets.
  static func column(in width: CGFloat, minimum: CGFloat, spacing: CGFloat = Metrics.cardSpacing) -> CGFloat {
    let count = max(((width + spacing) / (minimum + spacing)).rounded(.down), 1)
    return (width - spacing * (count - 1)) / count
  }
}
