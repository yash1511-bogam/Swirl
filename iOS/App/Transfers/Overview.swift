import Charts
import SwiftUI
import TorrentEngine

/// The capsule above the tab bar: what's moving, all together. While transfers are being chosen it holds what
/// can be done with them instead.
struct OverviewCapsule: View {
  @Environment(Navigator.self) private var navigator

  var body: some View {
    ZStack {
      if navigator.isSelecting {
        SelectionActions(ids: Array(navigator.selected)).transition(.blurReplace)
      } else {
        SpeedSummary().transition(.blurReplace)
      }
    }
    .barText()
    .moves(with: navigator.isSelecting)
  }
}

private struct SpeedSummary: View {
  @Environment(AppModel.self) private var app
  @Environment(TorrentStore.self) private var store
  @Environment(AppSettings.self) private var settings
  @Environment(Navigator.self) private var navigator
  @Environment(\.tabViewBottomAccessoryPlacement) private var placement

  var body: some View {
    let active = app.active, isInline = placement == .inline
    HStack(spacing: 12) {
      Button {
        navigator.showsOverview = true
      } label: {
        HStack(spacing: 12) {
          FillingAppIcon(progress: active.progress, size: 30)
          VStack(alignment: .leading, spacing: 2) {
            HStack(spacing: 8) {
              SpeedLabel(direction: .down, rate: store.downloadRate)
              if !isInline {
                SpeedLabel(direction: .up, rate: store.statistics.uploadRate)
                if settings.alternativeSpeedsEnabled {
                  Image(systemName: "tortoise.fill").font(.caption).foregroundStyle(.secondary).accessibilityLabel("Alternative speed limits are on")
                }
              }
            }
            .font(.subheadline.weight(.semibold))
            if !isInline {
              Text(caption(active)).font(.caption).foregroundStyle(.secondary).lineLimit(1).contentTransition(.numericText())
            }
          }
          Spacer(minLength: 0)
        }
        .contentShape(.rect)
      }
      .buttonStyle(.plain)
      .accessibilityHint("Opens the session overview")
      let resumes = active.isEmpty && store.canResumeAny
      Button {
        Haptics.play(.tick)
        if resumes { app.resumeAll() } else { app.pauseAll() }
      } label: {
        Label(resumes ? "Resume All" : "Pause All", systemImage: resumes ? "play.fill" : "pause.fill").fingerSized(width: Metrics.touch, height: Metrics.touch)
      }
      .labelStyle(.iconOnly)
      .font(.system(size: 17, weight: .semibold))
      .contentTransition(.symbolEffect(.replace))
      .buttonStyle(.pressSmall)
    }
    .padding(.leading, 16)
    .padding(.trailing, 4)
  }

  private func caption(_ active: ActiveTransfers) -> String {
    var parts = [String(localized: "\(active.items.count) transfers")]
    if let progress = active.progress { parts.append(Format.percent(progress)) }
    if let eta = active.eta { parts.append(String(localized: "\(Format.eta(eta)) remaining")) }
    return parts.joined(separator: " · ")
  }
}

private struct SelectionActions: View {
  @Environment(AppModel.self) private var app
  @Environment(TorrentStore.self) private var store
  @Environment(Navigator.self) private var navigator
  let ids: [TorrentID]
  /// Where the display folds, if the capsule lies across it.
  @State private var crease: CGRect?

  var body: some View {
    let chosen = store.torrents.filter { ids.contains($0.id) }
    let isSplit = crease.map { $0.height > $0.width } ?? false
    HStack(spacing: 0) {
      HStack(spacing: 0) {
        if chosen.contains(where: \.canResume) {
          button("Resume", "play.fill") { store.resume(ids) }
        } else {
          button("Pause", "pause.fill") { store.pause(ids) }
        }
        button("Force Start", "forward.end.fill") { store.forceStart(ids) }
        button("Copy Magnet Link", "link") {
          store.copyMagnetLinks(ids)
          Haptics.play(.success)
          navigator.say(String(localized: "Magnet link copied"), symbol: "link")
        }
      }
      // Three on either side of the fold, and nothing in it. Remove is next to it, away from both thumbs.
      .frame(width: isSplit ? crease.map { max($0.midX - 24 - 8, 0) } : nil)
      if isSplit { Color.clear.frame(width: 48, height: 1) }
      HStack(spacing: 0) {
        if !isSplit { share }
        button("Remove", "trash", tint: .red) { store.requestRemoval(ids, deleteData: false) }
        if isSplit { share }
        more
      }
    }
    .tint(.primary)
    .padding(.horizontal, 8)
    .disabled(ids.isEmpty)
    .opacity(ids.isEmpty ? 0.4 : 1)
    .onGeometryChange(for: CGRect?.self) { $0.crease } action: { crease = $0 }
  }

  private var share: some View { button("Share…", "square.and.arrow.up") { app.share(ids) } }

  private var more: some View {
    Menu {
      TransferMenu(ids: ids)
    } label: {
      Image(systemName: "ellipsis").font(.system(size: 18, weight: .semibold)).frame(maxWidth: .infinity, minHeight: Metrics.touch)
    }
    .accessibilityLabel("More")
  }

  private func button(_ title: LocalizedStringKey, _ symbol: String, tint: Color = .primary, action: @escaping () -> Void) -> some View {
    Button(action: action) {
      Label(title, systemImage: symbol).frame(maxWidth: .infinity, minHeight: Metrics.touch).contentShape(.rect)
    }
    .labelStyle(.iconOnly)
    .font(.system(size: 18, weight: .semibold))
    .foregroundStyle(tint)
    .contentTransition(.symbolEffect(.replace))
    .buttonStyle(.pressSmall)
    // So that a finger between two of them doesn't hit the wrong one.
    .padding(.horizontal, 4)
  }
}

/// The capsule opened up: speed over the last minutes, everything that's moving, and the limits.
struct SessionOverview: View {
  @Environment(AppModel.self) private var app
  @Environment(TorrentStore.self) private var store
  @Environment(AppSettings.self) private var settings
  @Environment(\.dismiss) private var dismiss
  @Environment(\.rail) private var rail
  @State private var halves: Halves?

  var body: some View {
    @Bindable var settings = settings
    let stats = store.statistics, active = app.active
    // Two columns where the display is wide and folds, so that nothing lies in the fold and most of it fits without scrolling.
    let columns = halves.map { AnyLayout(HStackLayout(alignment: .top, spacing: $0.gap)) } ?? AnyLayout(VStackLayout(spacing: 16))
    NavigationStack {
      ScrollView {
        columns {
          VStack(spacing: 16) {
            VStack(spacing: 8) {
              FillingAppIcon(progress: active.progress, size: 104)
                .shadow(color: .black.opacity(0.22), radius: 16, y: 10)
              Text(active.progress.map { Format.percent($0) } ?? "—")
                .font(.system(.largeTitle, design: .rounded, weight: .bold))
                .monospacedDigit()
                .contentTransition(.numericText())
              Text(active.eta.map { String(localized: "\(Format.eta($0)) remaining") } ?? (active.isEmpty ? String(localized: "Nothing is moving") : String(localized: "Sharing")))
                .foregroundStyle(.secondary)
            }
            .padding(.top, rail == nil ? 8 : Metrics.margin)

            VStack(spacing: 12) {
              HStack {
                Stat(title: "Download", value: Format.rate(store.downloadRate, idle: Format.zeroRate), symbol: "arrow.down", tint: .download)
                Stat(title: "Upload", value: Format.rate(stats.uploadRate, idle: Format.zeroRate), symbol: "arrow.up", tint: .upload)
              }
              SpeedChart(samples: app.history.samples).frame(height: 120).dynamicTypeSize(...DynamicTypeSize.xxLarge)
            }
            .padding(16)
            .card()

            SideBySide(spacing: 8) {
              bigButton("Resume All", "play.fill", isOn: store.canResumeAny) { app.resumeAll() }
              bigButton("Pause All", "pause.fill", isOn: store.canPauseAny) { app.pauseAll() }
            }
          }
          .frame(width: halves?.leading)

          VStack(spacing: 16) {
            Toggle(isOn: $settings.alternativeSpeedsEnabled) {
              Label("Alternative Speed Limits", systemImage: settings.alternativeSpeedsEnabled ? "tortoise.fill" : "tortoise")
            }
            .padding(16)
            .card(radius: 20)

            if !active.items.isEmpty {
              VStack(spacing: 12) {
                ForEach(active.items) { MovingRow(item: $0) }
              }
              .padding(16)
              .card()
            }

            StatGrid(spacing: 16) {
              Stat(title: "Active", value: store.activeCount.formatted())
              Stat(title: "Completed", value: store.completedCount.formatted())
              Stat(title: "Peers", value: stats.connectedPeers.formatted())
              Stat(title: "Downloaded", value: Format.bytes(stats.sessionDownloaded))
              Stat(title: "Uploaded", value: Format.bytes(stats.sessionUploaded))
              Stat(title: "DHT nodes", value: stats.dhtNodes.formatted())
            }
            .padding(16)
            .card()
            StorageBar()
            Text(stats.isListening
              ? "Accepting connections on \(stats.listenPort.formatted(.number.grouping(.never)))" : "Not accepting incoming connections")
              .font(.footnote)
              .foregroundStyle(.secondary)
          }
          .padding(.top, halves == nil ? 0 : Metrics.margin)
          .frame(width: halves?.trailing)
        }
        .frame(maxWidth: halves == nil ? Metrics.readable : nil)
        .padding(.horizontal, Metrics.margin)
        .padding(.bottom, 24)
        .frame(maxWidth: .infinity)
      }
      .onGeometryChange(for: Halves?.self) { $0.halves() } action: { halves = $0 }
      .onCanvas()
      .toolbar { ToolbarItem(placement: .cancellationAction) { Button("Close", systemImage: "xmark") { dismiss() } } }
    }
  }

  private func bigButton(_ title: LocalizedStringKey, _ symbol: String, isOn: Bool, action: @escaping () -> Void) -> some View {
    Button {
      Haptics.play(.tick)
      action()
    } label: {
      Label(title, systemImage: symbol)
        .font(.body.weight(.semibold))
        .lineLimit(1)
        .minimumScaleFactor(0.7)
        .frame(maxWidth: .infinity, minHeight: 54)
        .card(radius: 20)
    }
    .buttonStyle(.press)
    .disabled(!isOn)
    .opacity(isOn ? 1 : 0.45)
  }
}

/// One thing that's moving, with its own filling arrow.
private struct MovingRow: View {
  let item: ActiveTransfers.Item
  @Environment(\.dynamicTypeSize) private var typeSize

  var body: some View {
    HStack(spacing: 12) {
      FillingAppIcon(progress: item.progress, size: 30)
      VStack(alignment: .leading, spacing: 2) {
        Text(item.name).font(.subheadline.weight(.medium)).lineLimit(typeSize.isAccessibilitySize ? 3 : 1).truncationMode(.middle)
        SpeedLabel(direction: item.direction == .upload ? .up : .down, rate: item.rate).font(.caption).foregroundStyle(.secondary)
      }
      Spacer(minLength: 0)
      Text(item.progress.map { Format.percent($0) } ?? "—").font(.subheadline).monospacedDigit().foregroundStyle(.secondary)
    }
    .accessibilityElement(children: .combine)
  }
}

struct SpeedChart: View {
  let samples: [SpeedHistory.Sample]

  var body: some View {
    Chart(samples) { sample in
      AreaMark(x: .value("Time", sample.id), y: .value("Download", sample.download))
        .foregroundStyle(.linearGradient(colors: [.download.opacity(0.35), .download.opacity(0.02)], startPoint: .top, endPoint: .bottom))
        .interpolationMethod(.monotone)
      LineMark(x: .value("Time", sample.id), y: .value("Download", sample.download), series: .value("Direction", "Download"))
        .foregroundStyle(Color.download)
        .interpolationMethod(.monotone)
      LineMark(x: .value("Time", sample.id), y: .value("Upload", sample.upload), series: .value("Direction", "Upload"))
        .foregroundStyle(Color.upload)
        .interpolationMethod(.monotone)
    }
    .chartXAxis(.hidden)
    .chartXScale(domain: (samples.first?.id ?? 0)...max((samples.last?.id ?? 0), (samples.first?.id ?? 0) + 1))
    .chartYAxis {
      AxisMarks(position: .trailing, values: .automatic(desiredCount: 3)) { value in
        AxisGridLine().foregroundStyle(.quaternary)
        AxisValueLabel { if let rate = value.as(Double.self) { Text(Format.compactRate(rate)) } }
      }
    }
    .accessibilityLabel("Speed over the last few minutes")
  }
}

/// Free space where downloads are saved.
struct StorageBar: View {
  @Environment(AppSettings.self) private var settings
  @State private var space: (available: Int64, total: Int64)?

  var body: some View {
    VStack(spacing: 0) {
      if let space, space.total > 0 {
        VStack(alignment: .leading, spacing: 8) {
          HStack {
            Label(UIDevice.current.model, systemImage: UIDevice.current.userInterfaceIdiom == .pad ? "ipad" : "iphone")
            Spacer()
            Text("\(Format.bytes(space.available)) free").monospacedDigit().foregroundStyle(.secondary)
          }
          .font(.subheadline)
          ProgressBar(
            value: Double(space.total - space.available) / Double(space.total),
            tint: Double(space.available) / Double(space.total) < 0.05 ? .orange : .secondary, height: 6)
        }
        .padding(16)
        .card(radius: 20)
        .accessibilityElement(children: .combine)
      }
    }
    .task(id: settings.downloadFolderPath) {
      let keys: Set<URLResourceKey> = [.volumeAvailableCapacityForImportantUsageKey, .volumeAvailableCapacityKey, .volumeTotalCapacityKey]
      if let values = try? settings.downloadFolder.resourceValues(forKeys: keys), let total = values.volumeTotalCapacity {
        // Some drives only say how much is free, and nothing for important files.
        let important = values.volumeAvailableCapacityForImportantUsage ?? 0
        space = (important > 0 ? important : Int64(values.volumeAvailableCapacity ?? 0), Int64(total))
      }
    }
  }
}
