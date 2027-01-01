import SwiftUI
import TorrentEngine

/// What was downloaded from feeds and by which rule, the newest first: what was added, what was there already, and what
/// couldn't be added and why. Clearing it doesn't make series rules take episodes again; forgetting their episodes does.
struct FeedHistoryPage: View {
  @Environment(FeedStore.self) private var feeds
  @Environment(TorrentStore.self) private var store
  @Environment(Navigator.self) private var navigator
  @State private var filter: FeedHistoryFilter
  @State private var isClearing = false
  @State private var isResetting = false
  /// Rows lead to their transfers, except in the sheet where a rule is changed.
  private let opensTransfers: Bool

  init(filter: FeedHistoryFilter, opensTransfers: Bool = true) {
    _filter = State(initialValue: filter)
    self.opensTransfers = opensTransfers
  }

  private var entries: [FeedHistoryEntry] {
    feeds.rules.history.filter { entry in
      switch filter {
      case .everything: true
      case .byHand: entry.rule == nil
      case .rule(let id): entry.rule == id
      }
    }
  }

  /// The rule it shows, if it shows one that's still there.
  private var rule: FeedRule? {
    if case .rule(let id) = filter { return feeds.rules.rule(id) }
    return nil
  }

  var body: some View {
    let entries = entries
    Group {
      if entries.isEmpty { empty } else { list(entries) }
    }
    .onCanvas()
    .pageTitle(rule?.name ?? String(localized: "Feed History"))
    .toolbar {
      ToolbarItem(placement: .topBarTrailing) { filterMenu }
      ToolbarItem(placement: .topBarTrailing) {
        Menu("More", systemImage: "ellipsis") {
          if let rule, rule.series != nil {
            Button("Reset Episodes…", systemImage: "arrow.counterclockwise") {
              Haptics.play(.warning)
              isResetting = true
            }
            .disabled(!feeds.canChange)
          }
          Button("Clear History…", systemImage: "trash", role: .destructive) {
            Haptics.play(.warning)
            isClearing = true
          }
          .disabled(feeds.rules.history.isEmpty || !feeds.canChange)
        }
      }
    }
    .confirmationDialog(clearTitle, isPresented: $isClearing, titleVisibility: .visible) {
      Button("Clear History", role: .destructive, action: clear)
    } message: {
      Text("What was downloaded stays, and series rules still know which episodes they took.")
    }
    .confirmationDialog("Reset the Episodes of This Rule?", isPresented: $isResetting, titleVisibility: .visible) {
      Button("Reset Episodes", role: .destructive, action: reset)
    } message: {
      Text("It takes them again when they come, also ones it downloaded before.")
    }
  }

  private var empty: some View {
    ScrollView {
      ContentUnavailableView(
        "No History", systemImage: "clock.arrow.circlepath", description: Text(FeedRuleWords.lastDownload(nil))
      )
      .centredInFreeSpace()
    }
    .scrollBounceBehavior(.basedOnSize)
  }

  private func list(_ entries: [FeedHistoryEntry]) -> some View {
    let calendar = Calendar.current
    let days = Dictionary(grouping: entries) { calendar.startOfDay(for: $0.date) }.sorted { $0.key > $1.key }
    return SettingsForm {
      if let rule, let line = FeedRuleWords.stats(feeds.rules.stats[rule.id]) {
        Section { Label(line, systemImage: "bolt").foregroundStyle(.secondary) }
      }
      ForEach(days, id: \.key) { day in
        Section(Self.title(of: day.key)) {
          ForEach(day.value) { entry in FeedHistoryRow(entry: entry, opens: transfer(of: entry)) }
        }
      }
    }
  }

  private var filterMenu: some View {
    Menu {
      Picker("Show", selection: $filter.felt) {
        Label("All Rules and by Hand", systemImage: "tray.full").tag(FeedHistoryFilter.everything)
        Label("Downloaded by You", systemImage: "hand.tap").tag(FeedHistoryFilter.byHand)
        if !feeds.rules.rules.isEmpty {
          Section("Rules") {
            ForEach(feeds.rules.rules) { Text($0.name).tag(FeedHistoryFilter.rule($0.id)) }
          }
        }
      }
    } label: {
      Label("Show", systemImage: "line.3.horizontal.decrease.circle")
    }
  }

  /// The transfer an entry became, while it's still in the list.
  private func transfer(of entry: FeedHistoryEntry) -> TorrentID? {
    guard opensTransfers, let raw = entry.torrent else { return nil }
    let id = TorrentID(rawValue: raw)
    return store.torrents.contains { $0.id == id } ? id : nil
  }

  private var clearTitle: String {
    if let rule { return String(localized: "Clear the History of “\(rule.name)”?") }
    return String(localized: "Clear the Whole History?")
  }

  private func clear() {
    Motion.run { feeds.rules.clearHistory(rule: rule?.id) }
    Haptics.play(.success)
  }

  private func reset() {
    guard let rule else { return }
    feeds.rules.resetEpisodes(rule.id)
    Haptics.play(.success)
    navigator.say(String(localized: "Episodes reset"), symbol: "arrow.counterclockwise")
  }

  static func title(of day: Date) -> String {
    let calendar = Calendar.current
    if calendar.isDateInToday(day) { return String(localized: "Today") }
    if calendar.isDateInYesterday(day) { return String(localized: "Yesterday") }
    let isThisYear = calendar.isDate(day, equalTo: .now, toGranularity: .year)
    return isThisYear ? day.formatted(.dateTime.weekday(.wide).day().month(.wide)) : day.formatted(date: .long, time: .omitted)
  }
}

/// One thing that was downloaded: by which rule or by the person, from which feed, and how it went.
private struct FeedHistoryRow: View {
  @Environment(Navigator.self) private var navigator
  let entry: FeedHistoryEntry
  /// The transfer it became, if it's still there.
  let opens: TorrentID?

  var body: some View {
    let content = HStack(alignment: .top, spacing: 12) {
      Image(systemName: symbol).font(.title3).foregroundStyle(tint).frame(width: 28).accessibilityHidden(true)
      VStack(alignment: .leading, spacing: 2) {
        Text(entry.title).font(.subheadline.weight(.medium)).foregroundStyle(Color.primary).lineLimit(4)
        Text(caption).font(.caption).foregroundStyle(.secondary)
        if entry.outcome == .failed, let message = entry.message {
          Text(message).font(.caption).foregroundStyle(.orange).fixedSize(horizontal: false, vertical: true)
        }
      }
      Spacer(minLength: 0)
      if opens != nil {
        Image(systemName: "chevron.right").font(.footnote.weight(.semibold)).foregroundStyle(.tertiary).accessibilityHidden(true)
      }
    }
    if let opens {
      Button { navigator.show(opens) } label: { content.contentShape(.rect) }
        .accessibilityElement(children: .combine)
        .accessibilityHint("Opens the transfer")
    } else {
      content.accessibilityElement(children: .combine)
    }
  }

  private var symbol: String {
    switch entry.outcome {
    case .added: "arrow.down.circle.fill"
    case .alreadyThere: "checkmark.circle"
    case .failed: "exclamationmark.triangle.fill"
    }
  }

  private var tint: Color {
    switch entry.outcome {
    case .added: .download
    case .alreadyThere: .secondary
    case .failed: .orange
    }
  }

  private var caption: String {
    var parts = [entry.rule == nil ? String(localized: "Downloaded by you") : entry.ruleName, entry.feedTitle]
    if let episode = entry.episode { parts.append(episode) }
    switch entry.outcome {
    case .added: break
    case .alreadyThere: parts.append(String(localized: "It was there already"))
    case .failed: parts.append(String(localized: "Couldn’t be added"))
    }
    parts.append(entry.date.formatted(date: .omitted, time: .shortened))
    return parts.filter { !$0.isEmpty }.joined(separator: " · ")
  }
}
