import SwiftUI
import TorrentEngine

/// Which items the preview lists.
private enum PreviewFilter: Hashable {
  case fits, all
}

/// What a rule would do with the items there are now, and why, as rows of a form: how many it would download, wait for or
/// leave, and each item with its reasons.
struct FeedRulePreviewRows: View {
  @Environment(FeedStore.self) private var feeds
  /// Nil while they're being looked at.
  let entries: [FeedPreviewEntry]?
  /// Whether the rule is on, without which saving downloads nothing.
  let isOn: Bool
  @Binding var appliesNow: Bool
  @State private var filter = PreviewFilter.fits
  @State private var limit = 60

  var body: some View {
    if let entries {
      let fitting = entries.filter { $0.decision != .noMatch }
      let downloads = entries.filter { $0.decision == .download }.count
      counts(entries)
      if downloads > 0, isOn {
        Toggle("Download These When Saving", isOn: $appliesNow)
      }
      Picker("Show", selection: $filter.felt) {
        Text("What Fits").tag(PreviewFilter.fits)
        Text("Everything").tag(PreviewFilter.all)
      }
      .pickerStyle(.segmented)
      let shown = filter == .fits ? fitting : entries
      if shown.isEmpty {
        Text(entries.isEmpty ? "Its feeds have no items yet." : "Nothing fits yet. “Everything” shows why.")
          .font(.subheadline)
          .foregroundStyle(.secondary)
      } else {
        ForEach(shown.prefix(limit)) { FeedPreviewRow(entry: $0) }
        if shown.count > limit {
          Button("Show More") {
            Haptics.play(.tick)
            limit += 100
          }
        }
      }
    } else {
      HStack(spacing: 12) {
        ProgressView()
        Text("Looking at the feeds’ items…").foregroundStyle(.secondary)
      }
    }
  }

  private struct Count: Identifiable {
    let decision: FeedVerdict.Decision
    let number: Int
    let text: String
    var id: FeedVerdict.Decision { decision }
  }

  private func counts(_ entries: [FeedPreviewEntry]) -> some View {
    func number(_ decision: FeedVerdict.Decision) -> Int { entries.filter { $0.decision == decision }.count }
    let all = [
      Count(decision: .download, number: number(.download), text: String(localized: "Downloads now: \(number(.download))")),
      Count(decision: .wait, number: number(.wait), text: String(localized: "Waits: \(number(.wait))")),
      Count(decision: .skip, number: number(.skip), text: String(localized: "Left out: \(number(.skip))")),
      Count(decision: .otherRule, number: number(.otherRule), text: String(localized: "Another rule’s: \(number(.otherRule))")),
      Count(decision: .downloaded, number: number(.downloaded), text: String(localized: "Downloaded already: \(number(.downloaded))")),
      Count(decision: .noMatch, number: number(.noMatch), text: String(localized: "Doesn’t fit: \(number(.noMatch))")),
    ]
    let shown = all.filter { $0.decision == .download || $0.decision == .noMatch || $0.number > 0 }
    return FlowLayout(spacing: 8) {
      ForEach(shown) { count in
        Tag(title: count.text, symbol: FeedRuleWords.symbol(count.decision), tint: FeedRuleWords.tint(count.decision))
      }
    }
    .padding(.vertical, 4)
    .accessibilityElement(children: .combine)
  }
}

/// One item: what the rule would do with it, and why, which opens below it.
private struct FeedPreviewRow: View {
  @Environment(FeedStore.self) private var feeds
  @Environment(\.dynamicTypeSize) private var typeSize
  let entry: FeedPreviewEntry
  @State private var isOpen = false

  var body: some View {
    DisclosureGroup(isExpanded: $isOpen.animation(Motion.considerate(Motion.light))) {
      ForEach(Array(entry.reasons.enumerated()), id: \.offset) { _, reason in
        Label {
          Text(reason.text).font(.footnote).fixedSize(horizontal: false, vertical: true)
        } icon: {
          Image(systemName: reason.fits ? "checkmark.circle.fill" : "xmark.circle.fill").foregroundStyle(reason.fits ? Color.upload : Color.red)
        }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(reason.fits ? String(localized: "Fits: \(reason.text)") : String(localized: "Doesn’t fit: \(reason.text)"))
      }
    } label: {
      HStack(alignment: .top, spacing: 12) {
        Image(systemName: FeedRuleWords.symbol(entry.decision))
          .font(.title3)
          .foregroundStyle(FeedRuleWords.tint(entry.decision))
          .frame(width: 28)
          .accessibilityHidden(true)
        VStack(alignment: .leading, spacing: 2) {
          Text(entry.title).font(.subheadline.weight(.medium)).foregroundStyle(Color.primary).lineLimit(typeSize.isAccessibilitySize ? 6 : 3)
          Text(FeedRuleWords.decision(entry, rules: feeds.rules)).font(.caption.weight(.semibold)).foregroundStyle(FeedRuleWords.tint(entry.decision))
          if !caption.isEmpty { Text(caption).font(.caption).foregroundStyle(.secondary).lineLimit(2) }
        }
      }
      .accessibilityElement(children: .combine)
    }
  }

  private var caption: String {
    [entry.feedTitle, entry.episode, entry.quality, entry.published?.formatted(.relative(presentation: .named))]
      .compactMap { $0 }
      .filter { !$0.isEmpty }
      .joined(separator: " · ")
  }
}

/// The preview beside the rule, where there's room for both.
struct FeedRulePreviewList: View {
  let entries: [FeedPreviewEntry]?
  let isOn: Bool
  @Binding var appliesNow: Bool

  var body: some View {
    Form {
      Section {
        FeedRulePreviewRows(entries: entries, isOn: isOn, appliesNow: $appliesNow)
      } header: {
        Text("Preview")
      } footer: {
        Text("Over the items its feeds have now. Nothing is downloaded until you save.")
      }
      .listRowBackground(Color.cardFill)
    }
    .canvasForm()
  }
}
