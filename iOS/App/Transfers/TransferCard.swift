import SwiftUI
import TorrentEngine

/// A transfer as a card, or as a single line in the compact list.
struct TransferCard: View {
  @Environment(TorrentStore.self) private var store
  @Environment(\.dynamicTypeSize) private var typeSize
  let torrent: TorrentSnapshot
  var isCompact = false
  /// Nil unless transfers are being chosen.
  var isChosen: Bool?
  var isInspected = false
  var isLifted = false
  /// In two columns every card is equally high: with room for this many lines in its name, and for labels if any of them has some.
  var room: Room?
  struct Room {
    var name: Int, labels: Bool
  }
  /// What's beside the name: margins, the dial, and what's between them.
  static let besideName: CGFloat = 16 + 50 + 12 + 16
  /// The place in the queue, while its order is being changed.
  var position: Int?

  private var tint: Color { TransferStatusText.tint(torrent.activity) }
  private var progress: Double { torrent.activity == .checking ? (torrent.checkProgress ?? 0) : torrent.progress }
  private var isMoving: Bool { torrent.downloadRate >= 1 || torrent.uploadRate >= 1 }

  var body: some View {
    HStack(alignment: isCompact ? .center : .top, spacing: 12) {
      leading
      VStack(alignment: .leading, spacing: isCompact ? 2 : 4) {
        Text(torrent.name)
          .font(isCompact ? .subheadline.weight(.medium) : .headline)
          .lineLimit(room?.name ?? (typeSize.isAccessibilitySize ? 4 : isCompact ? 1 : 2), reservesSpace: room != nil)
          .truncationMode(.middle)
          .fixedSize(horizontal: false, vertical: true)
        status
        if !isCompact { numbers.padding(.top, 4) }
      }
      .frame(maxWidth: .infinity, alignment: .leading)
    }
    .padding(isCompact ? 12 : 16)
    // Room for the handle.
    .padding(.trailing, position == nil ? 0 : 40)
    // As tall as the one beside it.
    .frame(maxHeight: .infinity, alignment: isCompact ? .center : .top)
    .card(radius: isCompact ? 18 : Metrics.cardRadius, isLifted: isLifted)
    .overlay {
      if isChosen == true || isInspected {
        RoundedRectangle(cornerRadius: isCompact ? 18 : Metrics.cardRadius, style: .continuous).strokeBorder(Color.accentColor, lineWidth: 2)
      }
    }
    .contentShape(.rect(cornerRadius: Metrics.cardRadius))
    .accessibilityElement(children: .ignore)
    .accessibilityLabel(torrent.name)
    .accessibilityValue(spoken)
    .accessibilityAddTraits(isChosen == true ? [.isButton, .isSelected] : .isButton)
    .accessibilityIdentifier("card")
  }

  // MARK: Left

  @ViewBuilder private var leading: some View {
    let size: CGFloat = isCompact ? 38 : 50
    if let isChosen {
      Image(systemName: isChosen ? "checkmark.circle.fill" : "circle")
        .font(.system(size: size * 0.56, weight: .medium))
        .foregroundStyle(isChosen ? AnyShapeStyle(.tint) : AnyShapeStyle(.tertiary))
        .contentTransition(.symbolEffect(.replace))
        .frame(width: size, height: size)
        .transition(.pop)
    } else if let position {
      Text(position.formatted())
        .font(.system(size: size * 0.4, weight: .bold, design: .rounded))
        .monospacedDigit()
        .foregroundStyle(.secondary)
        .contentTransition(.numericText())
        .frame(width: size, height: size)
        .background(Color.well, in: .circle)
        .transition(.pop)
    } else {
      // The dial is a button of its own: tapping it pauses or resumes without opening the card.
      Button {
        // Not a server's transfer that this device may only look at.
        guard store.canControlShown else { return Haptics.play(.failure) }
        Haptics.play(.tick)
        store.togglePause([torrent.id])
      } label: {
        ProgressDial(
          value: progress, tint: tint, symbol: dialSymbol, size: size,
          isIndeterminate: torrent.activity == .fetchingMetadata)
      }
      .buttonStyle(.pressSmall)
      .transition(.pop)
    }
  }

  /// What the transfer is doing, or what tapping would do where that says more.
  private var dialSymbol: String {
    switch torrent.activity {
    case .downloading, .fetchingMetadata: "pause.fill"
    case .seeding: "arrow.up"
    case .paused, .stopped: torrent.isComplete ? "checkmark" : "play.fill"
    case .queuedForDownload, .queuedForSeeding: "clock.fill"
    case .checking: "arrow.trianglehead.2.clockwise.rotate.90"
    case .error: "exclamationmark"
    }
  }

  // MARK: Words and numbers

  /// What went wrong has to be read to its end. Where every card is equally high, it takes the place of the bar and the numbers.
  private var isProblem: Bool { torrent.activity == .error && room != nil }

  private var status: some View {
    HStack(alignment: room == nil ? .center : .firstTextBaseline, spacing: 8) {
      if isCompact {
        Text(compactStatus).monospacedDigit()
      } else {
        if isProblem {
          Text(verbatim: " ").frame(maxWidth: .infinity, alignment: .leading).overlay(alignment: .topLeading) {
            Text(status(torrent)).foregroundStyle(.red).lineLimit(3).fixedSize(horizontal: false, vertical: true)
          }
        } else {
          Text(status(torrent))
            .foregroundStyle(torrent.activity == .error ? AnyShapeStyle(.red) : AnyShapeStyle(.secondary))
            .lineLimit(typeSize.isAccessibilitySize ? room == nil ? 3 : 2 : torrent.activity == .error ? 3 : 1, reservesSpace: typeSize.isAccessibilitySize && room != nil)
        }
      }
      if torrent.priority > .normal {
        Image(systemName: torrent.priority.symbol).imageScale(.small).foregroundStyle(.tint)
      }
      if torrent.isForceStarted { Image(systemName: "forward.end.fill").imageScale(.small).foregroundStyle(.tint) }
      if torrent.destination != nil { Image(systemName: "externaldrive.badge.icloud").imageScale(.small) }
      if torrent.isPrivate { Image(systemName: "lock.fill").imageScale(.small) }
    }
    .font(isCompact ? .caption : .subheadline)
    .foregroundStyle(.secondary)
    .lineLimit(1)
  }

  private var compactStatus: String {
    var parts = [Format.percent(progress)]
    if torrent.downloadRate >= 1 { parts.append("↓ " + Format.rate(torrent.downloadRate)) }
    if torrent.uploadRate >= 1 { parts.append("↑ " + Format.rate(torrent.uploadRate)) }
    if !isMoving { parts.append(TransferStatusText.title(torrent.activity)) }
    return parts.joined(separator: "  ")
  }

  private var numbers: some View {
    let layout = typeSize.isAccessibilitySize ? AnyLayout(VStackLayout(alignment: .leading, spacing: 4)) : AnyLayout(HStackLayout(spacing: 12))
    return VStack(alignment: .leading, spacing: 8) {
      ProgressBar(value: progress, tint: tint, height: 6)
        .animation(Motion.isReduced ? nil : .smooth(duration: 0.7), value: progress)
        .opacity(isProblem ? 0 : 1)
      layout {
        if torrent.downloadRate >= 1 { SpeedLabel(direction: .down, rate: torrent.downloadRate) }
        if torrent.uploadRate >= 1 { SpeedLabel(direction: .up, rate: torrent.uploadRate) }
        if !isMoving, torrent.isComplete, torrent.ratio > 0 {
          Label(Format.ratio(torrent.ratio), systemImage: "arrow.up.arrow.down").labelStyle(TightLabelStyle())
        }
        if !typeSize.isAccessibilitySize { Spacer(minLength: 0) }
        Text(amount).foregroundStyle(.secondary).contentTransition(.numericText())
      }
      .font(.footnote.weight(.medium))
      .monospacedDigit()
      .lineLimit(1)
      .opacity(isProblem ? 0 : 1)
      // The upload half of a transfer to the cloud, under the download's.
      if let sending = torrent.sending, !isProblem { SendingLine(sending: sending) }
      // Why it shares less than it could from the cloud.
      if let seeding = torrent.cloudSeeding, seeding.notice != nil, !isProblem { CloudSeedingLine(status: seeding) }
      // Why it waits, in full: WaitLine.swift.
      if let reason = torrent.waitReason, !isProblem { WaitLine(reason: reason) }
      if !torrent.labels.isEmpty {
        HStack(spacing: 8) { ForEach(torrent.labels.prefix(3), id: \.self) { Tag(title: $0, symbol: "tag") } }
      } else if room?.labels == true {
        Tag(title: " ").hidden()
      }
    }
  }

  /// While it's moving, the line of speeds has no room for the size.
  private func status(_ torrent: TorrentSnapshot) -> String {
    // The reason it waits has a line of its own below the bar.
    if torrent.waitReason != nil, !isCompact { return TransferStatusText.title(torrent.activity) }
    let text = TransferStatusText.describe(torrent)
    return isMoving && torrent.hasMetadata && !torrent.isComplete ? "\(text) · \(Format.bytes(torrent.wantedSize))" : text
  }

  private var amount: String {
    guard torrent.hasMetadata else { return "—" }
    let size = Format.bytes(torrent.wantedSize)
    if torrent.isComplete { return size }
    return isMoving ? Format.percent(progress, precise: true) : String(localized: "\(Format.bytes(torrent.completedSize)) of \(size)")
  }

  private var spoken: String {
    var parts = [TransferStatusText.describe(torrent), Format.percent(progress)]
    if let reason = torrent.waitReason, !parts[0].contains(reason.message) { parts.append(reason.message) }
    if torrent.downloadRate >= 1 { parts.append(String(localized: "Download") + " " + Format.rate(torrent.downloadRate)) }
    if torrent.uploadRate >= 1 { parts.append(String(localized: "Upload") + " " + Format.rate(torrent.uploadRate)) }
    return parts.joined(separator: ", ")
  }
}

struct TightLabelStyle: LabelStyle {
  func makeBody(configuration: Configuration) -> some View {
    HStack(spacing: 4) {
      configuration.icon.imageScale(.small)
      configuration.title
    }
  }
}

/// What a card becomes while it's held: the same thing, lifted off the page, with more to read.
struct TransferPreview: View {
  let torrent: TorrentSnapshot

  var body: some View {
    let value = torrent.activity == .checking ? (torrent.checkProgress ?? 0) : torrent.progress
    VStack(alignment: .leading, spacing: 16) {
      HStack(spacing: 12) {
        ProgressDial(value: value, tint: TransferStatusText.tint(torrent.activity), symbol: TransferStatusText.symbol(torrent.activity), size: 56)
        VStack(alignment: .leading, spacing: 4) {
          Text(torrent.name).font(.headline).lineLimit(3)
          Text(TransferStatusText.describe(torrent)).font(.subheadline).foregroundStyle(.secondary)
        }
      }
      Grid(horizontalSpacing: 12, verticalSpacing: 12) {
        GridRow {
          Stat(title: "Download", value: Format.rate(torrent.downloadRate), symbol: "arrow.down", tint: .download)
          Stat(title: "Upload", value: Format.rate(torrent.uploadRate), symbol: "arrow.up", tint: .upload)
          Stat(title: "Size", value: torrent.hasMetadata ? Format.bytes(torrent.wantedSize) : "—")
        }
        GridRow {
          Stat(title: "Seeds", value: torrent.connectedSeeds.formatted())
          Stat(title: "Peers", value: torrent.connectedPeers.formatted())
          Stat(title: "Ratio", value: Format.ratio(torrent.ratio))
        }
      }
    }
    .padding(20)
    .frame(width: 340)
    .background(Color.cardFill)
  }
}
