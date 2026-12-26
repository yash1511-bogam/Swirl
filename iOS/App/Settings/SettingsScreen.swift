import SwiftUI
import TorrentEngine

/// The pages in Settings: the Mac's panes, and two for what only a phone has.
enum SettingsPage: String, CaseIterable, Identifiable, Hashable {
  case general, appearance, touch, notifications, widgets
  case downloads, queue, bandwidth, power
  case connection, privacy, advanced
  case help, openSource

  var id: String { rawValue }
  static let app: [SettingsPage] = [.general, .appearance, .touch, .notifications, .widgets]
  static let transfers: [SettingsPage] = [.downloads, .queue, .bandwidth, .power]
  static let network: [SettingsPage] = [.connection, .privacy, .advanced]
  static let about: [SettingsPage] = [.help, .openSource]

  var title: String {
    switch self {
    case .general: String(localized: "General")
    case .appearance: String(localized: "Appearance")
    case .touch: String(localized: "Touch")
    case .notifications: String(localized: "Notifications")
    case .widgets: String(localized: "Widgets")
    case .downloads: String(localized: "Downloads")
    case .queue: String(localized: "Queue")
    case .bandwidth: String(localized: "Bandwidth")
    case .power: String(localized: "Background and Battery")
    case .connection: String(localized: "Connection")
    case .privacy: String(localized: "Privacy")
    case .advanced: String(localized: "Advanced")
    case .help: String(localized: "Swirl Help")
    case .openSource: String(localized: "Open Source")
    }
  }

  var symbol: String {
    switch self {
    case .general: "gearshape"
    case .appearance: "circle.lefthalf.filled"
    case .touch: "hand.tap"
    case .notifications: "bell"
    case .widgets: "square.grid.2x2"
    case .downloads: "arrow.down.to.line"
    case .queue: "list.number"
    case .bandwidth: "gauge.with.dots.needle.67percent"
    case .power: "battery.75percent"
    case .connection: "network"
    case .privacy: "hand.raised"
    case .advanced: "slider.horizontal.3"
    case .help: "questionmark.circle"
    case .openSource: "heart"
    }
  }

  var tint: Color {
    switch self {
    case .general: .gray
    case .appearance: .indigo
    case .touch: .pink
    case .notifications: .red
    case .widgets: .purple
    case .downloads: .blue
    case .queue: .teal
    case .bandwidth: .orange
    case .power: .green
    case .connection: .cyan
    case .privacy: .blue
    case .advanced: .gray
    case .help: .accentColor
    case .openSource: .pink
    }
  }
}

struct SettingsScreen: View {
  @Environment(Navigator.self) private var navigator
  @Environment(TorrentStore.self) private var store

  var body: some View {
    @Bindable var navigator = navigator
    NavigationStack(path: $navigator.settings) {
      List {
        Section {
          HStack(spacing: 16) {
            LayeredArrow(size: 54)
            VStack(alignment: .leading, spacing: 2) {
              Text(verbatim: "Swirl").font(.title3.weight(.bold))
              Text("Version \(Bundle.main.shortVersion)").font(.subheadline).foregroundStyle(.secondary)
              Text("↓ \(Format.bytes(store.statistics.allTimeDownloaded))   ↑ \(Format.bytes(store.statistics.allTimeUploaded))")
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
      }
      .canvasForm()
      .navigationTitle(AppTab.settings.title)
      .navigationDestination(for: SettingsPage.self) { SettingsDetail(page: $0) }
    }
  }

  private func section(_ title: LocalizedStringKey, _ pages: [SettingsPage]) -> some View {
    Section(title) {
      ForEach(pages) { page in
        NavigationLink(value: page) {
          HStack(spacing: 14) {
            Image(systemName: page.symbol)
              .symbolVariant(.fill)
              .font(.system(size: 15, weight: .semibold))
              .foregroundStyle(.white)
              .frame(width: 31, height: 31)
              .background(page.tint.gradient, in: .rect(cornerRadius: 9, style: .continuous))
            Text(page.title)
          }
          .padding(.vertical, 2)
        }
      }
    }
    .listRowBackground(Color.cardFill)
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
      case .notifications: NotificationSettings()
      case .widgets: WidgetSettings()
      case .downloads: DownloadSettings()
      case .queue: QueueSettings()
      case .bandwidth: BandwidthSettings()
      case .power: PowerSettings()
      case .connection: ConnectionSettings()
      case .privacy: PrivacySettings()
      case .advanced: AdvancedSettings()
      case .help: HelpPage()
      case .openSource: OpenSourcePage()
      }
    }
    .navigationTitle(page.title)
    .navigationBarTitleDisplayMode(.inline)
  }
}

/// A form on the canvas, whose switches can be felt.
struct SettingsForm<Content: View>: View {
  @ViewBuilder var content: Content

  var body: some View {
    Form { content.listRowBackground(Color.cardFill) }
      .canvasForm()
      .scrollDismissesKeyboard(.interactively)
      .toggleStyle(TappedToggleStyle())
  }
}

private struct TappedToggleStyle: ToggleStyle {
  func makeBody(configuration: Configuration) -> some View {
    Toggle(isOn: configuration.$isOn) { configuration.label }
      .toggleStyle(.switch)
      .onChange(of: configuration.isOn) { Haptics.play(.tick) }
  }
}

/// A number with buttons to change it.
struct NumberRow: View {
  let title: LocalizedStringKey
  @Binding var value: Int
  let range: ClosedRange<Int>
  var step = 1

  var body: some View {
    Stepper(value: $value, in: range, step: step) {
      HStack {
        Text(title)
        Spacer()
        Text(value.formatted()).monospacedDigit().foregroundStyle(.secondary).contentTransition(.numericText())
      }
    }
    .onChange(of: value) { Haptics.play(.tick) }
    .animation(Motion.considerate(Motion.light), value: value)
  }
}
