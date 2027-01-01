import SwiftUI
import TorrentEngine

/// Why a transfer waits, in the engine's words (`WaitReason`), under its bar on the card. The device's own reasons are
/// orange, the queue's and the plans' grey.
struct WaitLine: View {
  let reason: WaitReason
  @Environment(\.dynamicTypeSize) private var typeSize

  var body: some View {
    Label {
      Text(reason.message).fixedSize(horizontal: false, vertical: true)
    } icon: {
      Image(systemName: ConditionsNotice.symbol(reason))
    }
    .labelStyle(TightLabelStyle())
    .font(.caption)
    .foregroundStyle(reason.isCondition ? AnyShapeStyle(.orange) : AnyShapeStyle(.secondary))
    .lineLimit(typeSize.isAccessibilitySize ? 6 : 3)
  }
}

/// Why a transfer waits, at the top of its page, with what can be done about it: go on anyway where that's safe, start it
/// at once past the queue, or the settings that decide.
struct WaitingCard: View {
  @Environment(AppSettings.self) private var settings
  @Environment(TorrentStore.self) private var store
  @Environment(Navigator.self) private var navigator
  let torrent: TorrentSnapshot
  let reason: WaitReason

  var body: some View {
    VStack(alignment: .leading, spacing: 12) {
      HStack(alignment: .top, spacing: 12) {
        Image(systemName: ConditionsNotice.symbol(reason))
          .font(.title3)
          .foregroundStyle(reason.isCondition ? AnyShapeStyle(.orange) : AnyShapeStyle(.secondary))
          .frame(width: 30)
          .accessibilityHidden(true)
        VStack(alignment: .leading, spacing: 4) {
          Text("Waiting").font(.subheadline.weight(.semibold))
          Text(reason.message).font(.subheadline).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
        }
        Spacer(minLength: 0)
      }
      .accessibilityElement(children: .combine)
      FlowLayout(spacing: 8) {
        // This device's conditions and pages only decide for its own transfers. A server's queue is on its Queue page here too.
        let isHere = store.remote == nil
        if isHere, settings.canAllowAnyway(reason) {
          Button("Continue") {
            Haptics.play(.tick)
            Motion.run { settings.allowAnyway(reason) }
          }
        }
        if case .queue = reason, !torrent.isForceStarted, store.canControlShown {
          Button("Force Start") {
            Haptics.play(.tick)
            store.forceStart([torrent.id])
          }
        }
        if isHere || page == .queue {
          Button(page.title) {
            Haptics.play(.tick)
            navigator.open(.settings)
            navigator.settings = [page]
          }
        }
      }
      .font(.subheadline.weight(.semibold))
      .buttonStyle(.bordered)
      .buttonBorderShape(.capsule)
      .padding(.leading, 42)
    }
    .padding(16)
    .frame(maxWidth: .infinity, alignment: .leading)
    .card(radius: 20)
  }

  /// Where what holds it back is set.
  private var page: SettingsPage {
    switch reason {
    case .queue: .queue
    case .timePlan: .bandwidth
    case .heat, .lowBattery, .notCharging, .roaming, .mobileData, .dataLimit, .otherNetwork, .avoidedNetwork, .networkNameUnknown, .inUse: .power
    }
  }
}
