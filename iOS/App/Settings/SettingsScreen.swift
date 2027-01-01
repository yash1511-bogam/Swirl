import SwiftUI
import TorrentEngine
import UserNotifications

/// The pages in Settings: the Mac's panes, and two for what only a phone has.
enum SettingsPage: String, CaseIterable, Identifiable, Hashable {
  case general, appearance, touch, haptics, notifications, widgets
  case downloads, categories, queue, bandwidth, power, statistics, backup
  case connection, privacy, advanced
  case help, openSource
  case terms, policy

  var id: String { rawValue }
  @MainActor static let app: [SettingsPage] =
    [.general, .appearance, .touch] + (Haptics.isAvailable ? [.haptics] : []) + [.notifications, .widgets]
  static let transfers: [SettingsPage] = [.downloads, .categories, .queue, .bandwidth, .power, .statistics, .backup]
  static let network: [SettingsPage] = [.connection, .privacy, .advanced]
  static let about: [SettingsPage] = [.help, .openSource]
  static let legal: [SettingsPage] = [.terms, .policy]

  var title: String {
    switch self {
    case .general: String(localized: "General")
    case .appearance: String(localized: "Appearance")
    case .touch: String(localized: "Gestures")
    case .haptics: String(localized: "Haptics")
    case .notifications: String(localized: "Notifications")
    case .widgets: String(localized: "Widgets")
    case .downloads: String(localized: "Downloads")
    case .categories: String(localized: "Categories")
    case .queue: String(localized: "Queue")
    case .bandwidth: String(localized: "Bandwidth")
    case .power: String(localized: "Background and Battery")
    case .statistics: String(localized: "Statistics")
    case .backup: String(localized: "Backup & Moving")
    case .connection: String(localized: "Connection")
    case .privacy: String(localized: "Privacy")
    case .advanced: String(localized: "Advanced")
    case .help: String(localized: "Swirl Help")
    case .openSource: String(localized: "Open Source")
    case .terms: Legal.current.terms.title
    case .policy: Legal.current.privacy.title
    }
  }

  var symbol: String {
    switch self {
    case .general: "gearshape"
    case .appearance: "circle.lefthalf.filled"
    case .touch: "hand.draw"
    case .haptics: "iphone.radiowaves.left.and.right"
    case .notifications: "bell"
    case .widgets: "square.grid.2x2"
    case .downloads: "arrow.down.to.line"
    case .categories: "folder"
    case .queue: "list.number"
    case .bandwidth: "gauge.with.dots.needle.67percent"
    case .power: "battery.75percent"
    case .statistics: "chart.bar.xaxis"
    case .backup: "externaldrive.badge.timemachine"
    case .connection: "network"
    case .privacy: "hand.raised"
    case .advanced: "slider.horizontal.3"
    case .help: "questionmark.circle"
    case .openSource: "heart"
    case .terms: "doc.text"
    case .policy: "lock"
    }
  }

  var hue: Hue {
    switch self {
    case .general, .advanced, .terms: .graphite
    case .appearance, .help: .amber
    case .touch, .openSource: .rose
    case .haptics: .orange
    case .categories: .amber
    case .notifications: .coral
    case .widgets, .queue: .teal
    case .downloads, .privacy: .blue
    case .bandwidth, .connection: .sky
    case .power, .policy: .green
    case .backup: .coral
    case .statistics: .rose
    }
  }
}

struct SettingsScreen: View {
  @Environment(AppModel.self) private var app
  @Environment(Navigator.self) private var navigator
  @Environment(TorrentStore.self) private var store
  @Environment(\.scenePhase) private var phase
  @State private var hasNotifications = true
  @Environment(\.dynamicTypeSize) private var typeSize
  @Environment(\.horizontalSizeClass) private var sizeClass
  @Environment(\.folds) private var folds
  @Environment(\.hasTwoSides) private var hasTwoSides
  @Environment(\.isStacked) private var isStacked
  @Environment(LogoFilm.self) private var film

  /// On the inner display of a phone that folds, the chosen page is on the other side of the fold instead of on top.
  private var isSplit: Bool { hasTwoSides && (sizeClass == .regular || isStacked) }

  var body: some View {
    Group {
      if folds {
        TwoSides(isSplit: isSplit) { pages } second: {
          let page = navigator.settings.first ?? .general
          NavigationStack { SettingsDetail(page: page) }.padding(.leading, isStacked ? 0 : 24 - Metrics.margin).id(page)
        }
      } else {
        pages
      }
    }
    .bottomRow()
    .asColumn()
    .task(id: phase) { hasNotifications = await app.notifier.status.isAllowed }
  }

  private var pages: some View {
    NavigationStack(path: Binding(get: { isSplit ? [] : navigator.settings }, set: { if !isSplit { navigator.settings = $0 } })) {
      List {
        if let release = app.updates.available { UpdateNotice(release: release) }
        Section {
          HStack(spacing: 16) {
            Logo(size: 54)
            VStack(alignment: .leading, spacing: 2) {
              Text(verbatim: "Swirl").font(.title3.weight(.bold))
              Text("Version \(Bundle.main.shortVersion)").font(.subheadline).foregroundStyle(.secondary)
              SideBySide(spacing: typeSize.isAccessibilitySize ? 2 : 8) {
                Text(verbatim: "↓ " + Format.bytes(store.statistics.allTimeDownloaded))
                Text(verbatim: "↑ " + Format.bytes(store.statistics.allTimeUploaded))
              }
              .font(.footnote)
              .monospacedDigit()
              .foregroundStyle(.secondary)
            }
          }
          .padding(.vertical, 4)
          .accessibilityElement(children: .combine)
        }
        .listRowBackground(Color.cardFill)
        section("App", SettingsPage.app)
        section("Transfers", SettingsPage.transfers)
        section("Network", SettingsPage.network)
        section("About", SettingsPage.about)
        section("Legal", SettingsPage.legal)
      }
      .scrollDisabled(film.isPlaying)
      .softBottomEdge()
      .canvasForm()
      .ignoresSafeArea(.container, edges: isSplit && !isStacked ? .trailing : [])
      .tabTitle(AppTab.settings.title)
      .navigationDestination(for: SettingsPage.self) { SettingsDetail(page: $0) }
    }
  }

  private func section(_ title: LocalizedStringKey, _ pages: [SettingsPage]) -> some View {
    Section(title) {
      ForEach(pages) { page in
        if isSplit {
          let isChosen = page == navigator.settings.first ?? .general
          Button {
            Haptics.play(.tick)
            navigator.settings = [page]
          } label: {
            label(page).frame(maxWidth: .infinity, alignment: .leading).contentShape(.rect)
          }
          .foregroundStyle(.primary)
          .accessibilityAddTraits(isChosen ? .isSelected : [])
          .listRowBackground(isChosen ? Color.accentColor.opacity(0.18) : Color.cardFill)
        } else {
          NavigationLink(value: page) { label(page) }.listRowBackground(Color.cardFill)
        }
      }
    }
  }

  private func label(_ page: SettingsPage) -> some View {
    HStack(spacing: 12) {
      Sign(symbol: page.symbol, hue: page.hue).frame(width: 30, height: 31)
      Text(page.title)
      // So that it's found by who said no at first.
      if page == .notifications, !hasNotifications {
        Spacer(minLength: 8)
        Text("Off").foregroundStyle(.secondary)
      }
    }
    .padding(.vertical, 2)
  }
}

struct SettingsDetail: View {
  let page: SettingsPage

  var body: some View {
    Group {
      switch page {
      case .general: GeneralSettings()
      case .appearance: AppearanceSettings()
      case .touch: TouchSettings()
      case .haptics: HapticSettings()
      case .notifications: NotificationSettings()
      case .widgets: WidgetSettings()
      case .downloads: DownloadSettings().serverSettings()
      case .categories: CategoriesPage().serverCategoriesNote()
      case .queue: QueueSettings().serverSettings()
      case .bandwidth: BandwidthSettings().serverSettings()
      case .power: PowerSettings()
      case .statistics: StatisticsPage()
      case .backup: BackupPage().serverBackups()
      case .connection: ConnectionSettings().serverSettings()
      case .privacy: PrivacySettings().serverSettings()
      case .advanced: AdvancedSettings().serverSettings()
      case .help: HelpPage()
      case .openSource: OpenSourcePage()
      case .terms: LegalText(kind: .terms, card: Color.cardFill, margin: Metrics.margin).softBottomEdge().onCanvas()
      case .policy: LegalText(kind: .privacy, card: Color.cardFill, margin: Metrics.margin).softBottomEdge().onCanvas()
      }
    }
    .pageTitle(page.title)
  }
}

/// A form on the canvas. The system's switches have their own haptics.
struct SettingsForm<Content: View>: View {
  @ViewBuilder var content: Content

  var body: some View {
    Form { content.listRowBackground(Color.cardFill) }
      .softBottomEdge()
      .canvasForm()
      .scrollDismissesKeyboard(.interactively)
  }
}

/// A number with buttons to change it.
struct NumberRow: View {
  let title: LocalizedStringKey
  @Binding var value: Int
  let range: ClosedRange<Int>
  var step = 1

  var body: some View {
    Stepper(value: $value.felt, in: range, step: step) {
      HStack {
        Text(title)
        Spacer()
        Text(value.formatted()).monospacedDigit().foregroundStyle(.secondary).contentTransition(.numericText())
      }
    }
    .animation(Motion.considerate(Motion.light), value: value)
  }
}
