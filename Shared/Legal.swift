import SwiftUI

/// The terms and the privacy policy, from App/Resources/Legal. The Android app reads the same files, so all of them say the same.
struct Legal: Decodable, Sendable {
  struct Section: Decodable, Sendable {
    let title: String
    /// Paragraphs, and points that begin with a dash.
    let body: [String]
  }
  struct Document: Decodable, Sendable {
    let title: String
    let intro: String
    let sections: [Section]
  }
  enum Kind: String, Identifiable, Sendable {
    case terms, privacy
    var id: String { rawValue }
  }

  let updated: String
  let terms: Document
  let privacy: Document

  func document(_ kind: Kind) -> Document { kind == .terms ? terms : privacy }

  /// In the app's language.
  static let current: Legal = {
    let language = Bundle.main.preferredLocalizations.first ?? "en"
    guard let url = Bundle.main.url(forResource: "Legal-\(language)", withExtension: "json") ?? Bundle.main.url(forResource: "Legal-en", withExtension: "json"),
      let data = try? Data(contentsOf: url), let legal = try? JSONDecoder().decode(Legal.self, from: data)
    else { fatalError("The app is damaged: its terms are missing.") }
    return legal
  }()

  /// The day it was last changed, in words.
  var date: String {
    (try? Date(updated, strategy: .iso8601.year().month().day()))?.formatted(Date.FormatStyle(date: .long, time: .omitted, timeZone: .gmt)) ?? updated
  }
}

/// One of the two texts: what it's about, and a card for each section.
struct LegalText<Background: ShapeStyle>: View {
  let kind: Legal.Kind
  let card: Background
  var margin: CGFloat = 16

  var body: some View {
    let document = Legal.current.document(kind)
    ScrollView {
      LazyVStack(alignment: .leading, spacing: 16) {
        VStack(alignment: .leading, spacing: 8) {
          Text("Last updated: \(Legal.current.date)").font(.footnote).foregroundStyle(.secondary)
          Text(verbatim: document.intro)
        }
        .padding(.horizontal, 4)
        ForEach(document.sections.indices, id: \.self) { index in
          let section = document.sections[index]
          VStack(alignment: .leading, spacing: 10) {
            Text(verbatim: "\(index + 1). \(section.title)").font(.headline).accessibilityAddTraits(.isHeader)
            ForEach(section.body.indices, id: \.self) { paragraph(section.body[$0]) }
          }
          .padding(20)
          .frame(maxWidth: .infinity, alignment: .leading)
          .background(card, in: .rect(cornerRadius: 24))
        }
      }
      .textSelection(.enabled)
      .frame(maxWidth: 640)
      .frame(maxWidth: .infinity)
      .padding(.horizontal, margin)
      .padding(.top, 8)
      .padding(.bottom, 24)
    }
  }

  @ViewBuilder private func paragraph(_ text: String) -> some View {
    if text.hasPrefix("- ") {
      HStack(alignment: .firstTextBaseline, spacing: 10) {
        Text(verbatim: "•").accessibilityHidden(true)
        Text(verbatim: String(text.dropFirst(2)))
      }
      .foregroundStyle(.primary.opacity(0.78))
    } else {
      Text(verbatim: text).foregroundStyle(.primary.opacity(0.78))
    }
  }
}

/// Says what using the app means, with both texts to read right there.
struct Acceptance: View {
  let open: (Legal.Kind) -> Void

  var body: some View {
    Text(words)
      .multilineTextAlignment(.center)
      .environment(\.openURL, OpenURLAction { url in
        guard let kind = Legal.Kind(rawValue: url.lastPathComponent) else { return .systemAction }
        open(kind)
        return .handled
      })
  }

  private var words: AttributedString {
    func link(_ kind: Legal.Kind) -> String { "[\(Legal.current.document(kind).title)](swirl-legal://read/\(kind.rawValue))" }
    let sentence = String(localized: "By using Swirl, you accept the \(link(.terms)) and the \(link(.privacy)).")
    return (try? AttributedString(markdown: sentence)) ?? AttributedString(sentence)
  }
}
