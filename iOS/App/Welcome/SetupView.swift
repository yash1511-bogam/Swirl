import SwiftUI
import UserNotifications

/// What Swirl can do and what it needs for it, one card at a time. The cards are a stack of things that follow
/// the finger, and each can be decided right on it.
struct SetupView: View {
  @Environment(AppModel.self) private var app
  @Environment(AppSettings.self) private var settings
  @Environment(PhoneSettings.self) private var phone
  @Binding var arrowFrame: CGRect
  let onFinish: () -> Void
  @Environment(\.dynamicTypeSize) private var typeSize
  @Environment(\.rail) private var rail

  private enum Card: Int, CaseIterable, Identifiable {
    case notifications, folder, network, background, haptics
    var id: Int { rawValue }

    /// Without something to vibrate there's nothing to say about it.
    @MainActor static let shown = allCases.filter { $0 != .haptics || Haptics.isAvailable }
  }

  @State private var card: Card? = .notifications
  @State private var status: UNAuthorizationStatus = .notDetermined
  @State private var isPicking = false
  /// A finger is moving the cards, rather than the button.
  @State private var isTouched = false

  var body: some View {
    @Bindable var phone = phone
    GeometryReader { geometry in
      // On a display that's wide and folds, the words have one side and the cards the other.
      let halves = typeSize.isAccessibilitySize ? nil : geometry.halves(margin: 0)
      // Standing like a laptop, the cards have the upper half and the button the lower one.
      let bend = halves == nil ? geometry.bend.flatMap { $0.width > $0.height ? $0 : nil } : nil
      // The cards need the room more than the words above them do. Closed, a phone that folds is wide but not tall.
      let isShort = halves == nil && (geometry.size.height < (rail == nil ? 560 : 700) || typeSize.isAccessibilitySize || bend != nil)
      let sides = halves.map { AnyLayout(HStackLayout(spacing: $0.gap)) } ?? AnyLayout(VStackLayout(spacing: 0))
      sides {
        if !isShort {
          VStack(spacing: 0) {
            LayeredArrow(size: 84)
              .onGeometryChange(for: CGRect.self) { $0.frame(in: .global) } action: { arrowFrame = $0 }
              .padding(.top, 8)
            Text("Welcome to Swirl").font(.title.weight(.bold)).padding(.top, 16)
            Text("Choose what Swirl can do. You can change any of these later in Settings.")
              .font(.subheadline)
              .foregroundStyle(.secondary)
              .multilineTextAlignment(.center)
              .padding(.horizontal, 36)
              .padding(.top, 4)
          }
          .frame(width: halves?.leading)
        }
        VStack(spacing: 0) {
          // Beside something else, the cards end where their side does.
          deck(margin: max(28, ((halves?.trailing ?? geometry.size.width) - Self.cardWidth) / 2), isClipped: halves != nil || rail != nil)
            .frame(height: bend?.minY)
          if let bend { Spacer(minLength: bend.height) }
          dots.padding(.bottom, 16)
          BigButton(title: isLast ? "Start Using Swirl" : "Continue", action: next).padding(.bottom, 12)
          Text("Swirl never collects analytics.").font(.caption).foregroundStyle(.secondary).padding(.bottom, 8)
        }
        .frame(width: halves?.trailing)
      }
      .frame(maxWidth: .infinity, maxHeight: .infinity)
    }
    .onCanvas()
    .task { status = await app.notifier.status }
    #if DEBUG
    .onAppear { if let number = Demo.value("-card").flatMap(Int.init) { card = Card(rawValue: number) } }
    #endif
    .fileImporter(isPresented: $isPicking, allowedContentTypes: [.folder]) { result in
      guard case .success(let url) = result else { return }
      FolderAccess.remember(url)
      settings.downloadLocation = .folder(url)
      Haptics.play(.success)
    }
  }

  private var isLast: Bool { card == Card.shown.last }

  private static let cardWidth: CGFloat = 420

  private func deck(margin: CGFloat, isClipped: Bool) -> some View {
    ScrollView(.horizontal) {
      HStack(spacing: 12) {
        ForEach(Card.shown) { card in
          page(card)
            .containerRelativeFrame(.horizontal) { width, _ in min(width, Self.cardWidth) }
            // All of them are the same size, whatever they say.
            .containerRelativeFrame(.vertical) { height, _ in min(height - 48, 440) }
            .scrollTransition(axis: .horizontal) { content, phase in
              content.scaleEffect(1 - abs(phase.value) * 0.05).opacity(1 - abs(phase.value) * 0.45)
            }
            .id(card)
        }
      }
      .scrollTargetLayout()
      .padding(.vertical, 24)
    }
    .contentMargins(.horizontal, margin, for: .scrollContent)
    // A short push is enough for the next card, and it's never more than one.
    .scrollTargetBehavior(.viewAligned(limitBehavior: .alwaysByOne))
    .scrollPosition(id: $card, anchor: .center)
    .scrollIndicators(.hidden)
    .scrollClipDisabled(!isClipped)
    .endsBeforeRail()
    .onScrollPhaseChange { _, phase in if phase == .interacting { isTouched = true } else if phase == .idle { isTouched = false } }
    .onChange(of: card) { if isTouched { Haptics.play(.tick) } }
  }

  private var dots: some View {
    HStack(spacing: 8) {
      ForEach(Card.shown) { item in
        Capsule()
          .fill(item == card ? AnyShapeStyle(.tint) : AnyShapeStyle(.quaternary))
          .frame(width: item == card ? 24 : 8, height: 8)
      }
    }
    .moves(Motion.light, with: card)
    .accessibilityHidden(true)
  }

  // MARK: Cards

  @ViewBuilder private func page(_ card: Card) -> some View {
    switch card {
    case .notifications:
      SetupCard(symbol: "bell.badge", hue: .coral, title: "Notifications", detail: "Know when a download finishes or needs attention, and play or open it from there.") {
        switch status {
        case .authorized, .provisional, .ephemeral: GrantedBadge()
        case .denied: SetupButton("Open Settings") { openSystemSettings() }
        default:
          SetupButton("Allow") {
            Task {
              let isAllowed = await app.notifier.requestAuthorization()
              status = await app.notifier.status
              if isAllowed { Haptics.play(.success) }
            }
          }
        }
      }
    case .folder:
      SetupCard(
        symbol: "folder", hue: .blue, title: "Download Location",
        detail: "Downloads are in the Files app, under Swirl. You can choose another folder, such as one in iCloud Drive or on a drive you connect."
      ) {
        VStack(spacing: 12) {
          LocationLabel(location: settings.downloadLocation).font(.subheadline.weight(.medium)).foregroundStyle(.secondary)
          SetupButton("Choose…", isQuiet: true) { isPicking = true }
        }
      }
    case .network:
      SetupCard(symbol: "network", hue: .teal, title: "Local Network", detail: "Find peers on your network for faster transfers. iOS will ask for permission.") {
        if settings.localNetworkRequested { GrantedBadge(title: "Requested") } else {
          SetupButton("Allow") {
            Haptics.play(.success)
            Motion.run { settings.localNetworkRequested = true }
          }
        }
      }
    case .background:
      SetupCard(
        symbol: "lock.iphone", hue: .green, title: "While You’re Away",
        detail: "Downloads can carry on after you leave the app, and show how far they are on your Lock Screen and in the Dynamic Island."
      ) {
        @Bindable var phone = phone
        @Bindable var settings = settings
        VStack(spacing: 12) {
          Toggle("Continue in the background", isOn: $phone.continuesInBackground)
          Toggle("Live Activities", isOn: $settings.showLiveActivity)
        }
        .font(.subheadline.weight(.medium))
      }
    case .haptics:
      SetupCard(symbol: "hand.tap", hue: .rose, title: "Haptics", detail: "Swirl answers your touch: a tick for a notch, a soft thud when something lands.") {
        @Bindable var phone = phone
        VStack(spacing: 12) {
          HapticTrack(isOn: phone.haptics)
          Toggle("Haptics", isOn: $phone.haptics).font(.subheadline.weight(.medium))
        }
      }
    }
  }

  private func next() {
    guard let card, let following = Card(rawValue: card.rawValue + 1), Card.shown.contains(following) else { return finish() }
    withAnimation(Motion.considerate(Motion.heavy)) { self.card = following }
  }

  private func finish() {
    // Peers on the local network are part of normal operation. iOS asks the first time Swirl reaches them.
    settings.localNetworkRequested = true
    Haptics.play(.success)
    Motion.run(Motion.heavy, onFinish)
  }
}

private struct SetupCard<Control: View>: View {
  let symbol: String
  let hue: Hue
  let title: LocalizedStringKey
  let detail: LocalizedStringKey
  @ViewBuilder let control: Control

  var body: some View {
    ViewThatFits(in: .vertical) {
      content
      ScrollView { content }
    }
    .card(radius: 34)
    .accessibilityElement(children: .contain)
  }

  private var content: some View {
    VStack(spacing: 0) {
      Spacer(minLength: 0)
      // The sign is a little nearer than the card, so it goes a little further.
      Sign(symbol: symbol, hue: hue, size: 58)
        .frame(height: 72)
        .scrollTransition(axis: .horizontal) { content, phase in content.offset(x: phase.value * 22) }
      Text(title).font(.title2.weight(.bold)).padding(.top, 20)
      Text(detail).font(.body).foregroundStyle(.secondary).multilineTextAlignment(.center).fixedSize(horizontal: false, vertical: true).padding(.top, 8)
      Spacer(minLength: 16)
      control
    }
    .padding(24)
    .frame(maxWidth: .infinity, maxHeight: .infinity)
  }
}

private struct SetupButton: View {
  let title: LocalizedStringKey
  var isQuiet = false
  let action: () -> Void

  init(_ title: LocalizedStringKey, isQuiet: Bool = false, action: @escaping () -> Void) {
    self.title = title
    self.isQuiet = isQuiet
    self.action = action
  }

  var body: some View {
    Button(action: action) {
      Text(title)
        .font(.headline)
        .foregroundStyle(.tint)
        .padding(.horizontal, 24)
        .frame(minHeight: 48)
        .background(isQuiet ? AnyShapeStyle(Color.well) : AnyShapeStyle(Color.accentColor.opacity(0.14)), in: .capsule)
    }
    .buttonStyle(.press)
  }
}

private struct GrantedBadge: View {
  var title: LocalizedStringKey = "Allowed"

  var body: some View {
    Label(title, systemImage: "checkmark.circle.fill").font(.headline).foregroundStyle(.green).frame(minHeight: 48).transition(.pop)
  }
}

/// A knob on a track with notches, only there to be felt.
struct HapticTrack: View {
  let isOn: Bool
  @State private var position: CGFloat = 0.5
  @State private var start: CGFloat?
  @State private var notch = 4
  private let notches = 9

  var body: some View {
    GeometryReader { geometry in
      let room = geometry.size.width - 48
      ZStack(alignment: .leading) {
        Capsule().fill(Color.well)
        HStack(spacing: 0) {
          ForEach(0..<notches, id: \.self) { index in
            Circle().fill(.primary.opacity(index == notch ? 0 : 0.18)).frame(width: 5, height: 5).frame(maxWidth: .infinity)
          }
        }
        .padding(.horizontal, 24 - room / CGFloat(notches - 1) / 2)
        Circle()
          .fill(.white)
          .overlay { LayeredArrow(size: 28) }
          .shadow(color: .black.opacity(0.18), radius: start == nil ? 5 : 10, y: start == nil ? 2 : 6)
          .frame(width: 48, height: 48)
          .scaleEffect(start == nil ? 1 : 1.1)
          .offset(x: position * room)
          .gesture(
            DragGesture(minimumDistance: 0, coordinateSpace: .global)
              .onChanged { drag in
                if start == nil {
                  Haptics.play(.lift)
                  withAnimation(Motion.considerate(Motion.light)) { start = position }
                }
                position = Motion.bounded((start ?? 0.5) + drag.translation.width / max(room, 1), in: 0...1, limit: 0.12)
                let new = min(max(Int((position * CGFloat(notches - 1)).rounded()), 0), notches - 1)
                if new != notch {
                  notch = new
                  Haptics.play(.tick)
                }
              }
              .onEnded { drag in
                let rest = CGFloat(notch) / CGFloat(notches - 1)
                withAnimation(Motion.release(velocity: drag.velocity.width, distance: (rest - position) * room, bounce: 0.35)) {
                  position = rest
                  start = nil
                }
                Haptics.play(.land)
              })
      }
    }
    .frame(height: 48)
    .opacity(isOn ? 1 : 0.5)
    .accessibilityHidden(true)
  }
}
