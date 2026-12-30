import ServiceManagement
import SwiftUI
import UserNotifications

/// Shown once on first launch: what Swirl can do and what it needs for it, on the same pile of cards as on the iPhone. Each can be decided right on it,
/// and everything here can be changed later in Settings.
struct PermissionsOnboardingView: View {
  @Environment(AppSettings.self) private var settings
  @Environment(\.dismiss) private var dismiss
  @AppStorage("hasCompletedOnboarding") private var hasCompletedOnboarding = false

  private enum Card: CaseIterable { case notifications, folder, network, torrents, login, menuBar }

  @State private var index = 0
  @State private var notificationStatus: UNAuthorizationStatus = .notDetermined
  @State private var launchAtLogin = SMAppService.mainApp.status == .enabled
  @State private var isDefaultApp = false
  @State private var reading: Legal.Kind?

  /// Wide, like the windows and displays of a Mac, and larger where there's room for it.
  private var shape: CardShape {
    let isLarge = (NSScreen.main?.visibleFrame.height ?? 800) >= 920
    return .fitting(isLarge ? CGSize(width: 620, height: 330) : CGSize(width: 540, height: 280))
  }
  private var isLast: Bool { index == Card.allCases.count - 1 }

  var body: some View {
    VStack(spacing: 0) {
      VStack(spacing: 6) {
        Image(nsImage: NSApp.applicationIconImage)
          .resizable()
          .frame(width: 72, height: 72)
          .accessibilityHidden(true)
        Text("Welcome to Swirl")
          .font(.title.weight(.semibold))
        Text("Choose what Swirl can do. You can change any of these later in Settings.")
          .font(.callout)
          .foregroundStyle(.secondary)
          .multilineTextAlignment(.center)
      }
      .padding(.top, 26)
      .padding(.horizontal, 40)

      CardStack(count: Card.allCases.count, top: $index, size: shape.size, radius: 26, color: Color(nsColor: .controlBackgroundColor)) { index, gone in
        page(Card.allCases[index], isTop: index == self.index, gone: gone)
      }
      .padding(.vertical, 20)

      HStack(spacing: 7) {
        ForEach(Card.allCases.indices, id: \.self) { item in
          Capsule()
            .fill(item == index ? AnyShapeStyle(.tint) : AnyShapeStyle(.quaternary))
            .frame(width: item == index ? 20 : 7, height: 7)
        }
      }
      .animation(.spring(duration: 0.32, bounce: 0.24), value: index)
      .accessibilityHidden(true)

      HStack {
        // Always there, so that the other one stays in the middle.
        Button("Back") { index -= 1 }
          .buttonStyle(.glass)
          .keyboardShortcut(.leftArrow, modifiers: [])
          .opacity(index > 0 ? 1 : 0)
          .disabled(index == 0)
        Spacer()
        Button(isLast ? "Start Using Swirl" : "Continue") { if isLast { finish() } else { index += 1 } }
          .buttonStyle(.glassProminent)
          .keyboardShortcut(.defaultAction)
      }
      .controlSize(.large)
      .padding(.horizontal, 28)
      .padding(.top, 14)
      .background {
        // The arrow does the same as on a card's edge.
        Button("Continue") { if !isLast { index += 1 } }.keyboardShortcut(.rightArrow, modifiers: []).opacity(0).accessibilityHidden(true)
      }

      Acceptance { reading = $0 }
        .font(.caption)
        .foregroundStyle(.secondary)
        .padding(.horizontal, 40)
        .padding(.top, 14)
        .padding(.bottom, 20)
    }
    .frame(width: shape.size.width + 140)
    .background(Color.canvas)
    .interactiveDismissDisabled()
    .sheet(item: $reading) { LegalSheet(kind: $0) }
    .task {
      await refreshNotificationStatus()
      isDefaultApp = DefaultTorrentApp.isDefault
    }
    .onChange(of: launchAtLogin) { _, enabled in
      do {
        if enabled { try SMAppService.mainApp.register() } else { try SMAppService.mainApp.unregister() }
      } catch {
        launchAtLogin = SMAppService.mainApp.status == .enabled
      }
    }
  }

  // MARK: Cards

  @ViewBuilder private func page(_ card: Card, isTop: Bool, gone: CGFloat) -> some View {
    @Bindable var settings = settings
    switch card {
    case .notifications:
      PermissionCard(symbol: "bell.badge", hue: .coral, title: "Notifications", detail: "Know when a download finishes or needs attention.", shape: shape, isTop: isTop, gone: gone) {
        switch notificationStatus {
        case .authorized, .provisional, .ephemeral:
          GrantedBadge()
        case .denied:
          Button("Open Settings") {
            if let url = URL(string: "x-apple.systempreferences:com.apple.Notifications-Settings.extension") { NSWorkspace.shared.open(url) }
          }
        default:
          Button("Allow") {
            Task {
              _ = try? await UNUserNotificationCenter.current().requestAuthorization(options: [.alert, .sound, .badge])
              await refreshNotificationStatus()
            }
          }
        }
      }
    case .folder:
      PermissionCard(
        symbol: "folder", hue: .blue, title: "Download Location",
        detail: "Saving to \(FileManager.default.displayName(atPath: settings.downloadFolderPath)). Choose another folder to give Swirl access to it.", shape: shape, isTop: isTop, gone: gone
      ) {
        Button("Choose…", action: chooseFolder)
      }
    case .network:
      PermissionCard(
        symbol: "network", hue: .teal, title: "Local Network", detail: "Find peers on your network for faster transfers. macOS will ask for permission.", shape: shape, isTop: isTop, gone: gone
      ) {
        if settings.localNetworkRequested { GrantedBadge(title: "Requested") } else { Button("Allow") { settings.localNetworkRequested = true } }
      }
    case .torrents:
      PermissionCard(symbol: "link", hue: .sky, title: "Default Torrent App", detail: "Open .torrent files and magnet links in Swirl.", shape: shape, isTop: isTop, gone: gone) {
        if isDefaultApp { GrantedBadge() } else {
          Button("Make Default") {
            Task {
              await DefaultTorrentApp.makeDefault()
              isDefaultApp = DefaultTorrentApp.isDefault
            }
          }
        }
      }
    case .login:
      PermissionCard(symbol: "power", hue: .green, title: "Open at Login", detail: "Keep seeding and finish downloads without opening Swirl yourself.", shape: shape, isTop: isTop, gone: gone) {
        Toggle("Open at Login", isOn: $launchAtLogin).toggleStyle(.switch).holdsCard()
      }
    case .menuBar:
      PermissionCard(symbol: "menubar.rectangle", hue: .graphite, title: "Menu Bar", detail: "Check speeds and control transfers from an icon in the menu bar.", shape: shape, isTop: isTop, gone: gone) {
        Toggle("Show in Menu Bar", isOn: $settings.showMenuBarItem).toggleStyle(.switch).holdsCard()
      }
    }
  }

  private func chooseFolder() {
    let panel = NSOpenPanel()
    panel.canChooseDirectories = true
    panel.canChooseFiles = false
    panel.canCreateDirectories = true
    panel.directoryURL = settings.downloadFolder
    panel.prompt = String(localized: "Choose")
    if panel.runModal() == .OK, let url = panel.url {
      FolderAccess.remember(url)
      settings.downloadFolderPath = url.path
    }
  }

  private func refreshNotificationStatus() async {
    notificationStatus = await UNUserNotificationCenter.current().notificationSettings().authorizationStatus
  }

  private func finish() {
    // Peers on the local network are part of normal operation; macOS asks for permission
    // the first time Swirl reaches them.
    if !settings.localNetworkRequested { settings.localNetworkRequested = true }
    hasCompletedOnboarding = true
    dismiss()
  }
}

/// All of them are the same size, with their signs, words and buttons on the same lines, whatever they say.
private struct PermissionCard<Control: View>: View {
  let symbol: String
  let hue: Hue
  let title: LocalizedStringKey
  let detail: LocalizedStringKey
  let shape: CardShape
  let isTop: Bool
  let gone: CGFloat
  @ViewBuilder var control: Control
  @Environment(\.colorScheme) private var scheme

  var body: some View {
    HStack(spacing: 0) {
      SignSheets(symbol: symbol, hue: hue, size: shape.sign, isTop: isTop, gone: gone)
        .frame(width: shape.field - 10)
        .frame(maxHeight: .infinity)
        .background(hue.color(in: scheme).opacity(0.1), in: .rect(cornerRadius: 16, style: .continuous))
      VStack(alignment: .leading, spacing: 0) {
        Spacer(minLength: 0)
        Text(title)
          .font((shape.isRoomy ? Font.title : .title2).weight(.semibold))
        Text(detail)
          .font(shape.isRoomy ? .title3 : .body)
          .foregroundStyle(.secondary)
          .fixedSize(horizontal: false, vertical: true)
          .padding(.top, 6)
        control
          .controlSize(.large)
          .frame(minHeight: 32)
          .padding(.top, 20)
        Spacer(minLength: 0)
      }
      .frame(maxWidth: .infinity, alignment: .leading)
      .padding(.leading, 26)
      .padding(.trailing, 18)
    }
    .padding(10)
    .accessibilityElement(children: .contain)
  }
}

/// One of the two texts in a window of its own size.
struct LegalSheet: View {
  let kind: Legal.Kind
  @Environment(\.dismiss) private var dismiss

  var body: some View {
    NavigationStack {
      LegalText(kind: kind, card: Color(nsColor: .controlBackgroundColor), margin: 20)
        .navigationTitle(Legal.current.document(kind).title)
        .toolbar { ToolbarItem(placement: .confirmationAction) { Button("Done") { dismiss() } } }
    }
    .frame(width: 600, height: 560)
  }
}

private struct GrantedBadge: View {
  var title: LocalizedStringKey = "Allowed"

  var body: some View {
    Label(title, systemImage: "checkmark.circle.fill")
      .font(.callout.weight(.medium))
      .foregroundStyle(.green)
  }
}
