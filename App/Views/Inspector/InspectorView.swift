import SwiftUI
import TorrentEngine

enum InspectorTab: String, CaseIterable, Identifiable {
  case general, files, peers, trackers, pieces, activity
  var id: String { rawValue }
  var title: String {
    switch self {
    case .general: String(localized: "General")
    case .files: String(localized: "Files")
    case .peers: String(localized: "Peers")
    case .trackers: String(localized: "Trackers")
    case .pieces: String(localized: "Pieces")
    case .activity: String(localized: "Activity")
    }
  }
  var symbol: String {
    switch self {
    case .general: "info.circle"
    case .files: "folder"
    case .peers: "person.2"
    case .trackers: "antenna.radiowaves.left.and.right"
    case .pieces: "square.grid.3x3.fill"
    case .activity: "chart.xyaxis.line"
    }
  }
}

/// The inspector, presented as a floating Liquid Glass panel beside the transfer list.
struct InspectorPanel: View {
  @Environment(TorrentStore.self) private var store
  @AppStorage("inspectorTab") private var tab: InspectorTab = .general
  @State private var details: TorrentDetails?

  var body: some View {
    VStack(spacing: 0) {
      Color.clear.frame(height: PanelMetrics.toolbarZone)
      if let torrent = store.singleSelection {
        InspectorHeader(torrent: torrent)
          .padding(.horizontal, 18)
          .padding(.top, 6)

        Picker("Section", selection: $tab) {
          ForEach(InspectorTab.allCases) { tab in
            Label(tab.title, systemImage: tab.symbol)
              .labelStyle(.iconOnly)
              .help(tab.title)
              .tag(tab)
          }
        }
        .pickerStyle(.segmented)
        .labelsHidden()
        .padding(.horizontal, 18)
        .padding(.top, 14)
        .padding(.bottom, 6)

        Group {
          if let details, details.snapshot.id == torrent.id {
            switch tab {
            case .general: GeneralTab(torrent: torrent, details: details)
            case .files: FilesTab(torrent: torrent, files: details.files)
            case .peers: PeersTab(torrent: torrent, peers: details.peers)
            case .trackers:
              VStack(spacing: 0) {
                TrackersTab(torrent: torrent, trackers: details.trackers)
                Divider()
                // Web servers with the torrent's files: WebSeedsSection.swift.
                WebSeedsSection(torrent: torrent, seeds: details.webSeeds, isOff: details.webSeedsAreOff)
              }
            case .pieces: PiecesTab(pieces: details.pieces, torrent: torrent)
            case .activity: ActivityTab(details: details)
            }
          } else {
            ProgressView()
              .controlSize(.small)
              .frame(maxWidth: .infinity, maxHeight: .infinity)
          }
        }
        .frame(maxHeight: .infinity, alignment: .top)
        // What scrolls on fades out above the buttons, instead of being cut through the middle of a line.
        .mask { VStack(spacing: 0) { Color.black; LinearGradient(colors: [.black, .clear], startPoint: .top, endPoint: .bottom).frame(height: 16) } }
        .transition(.opacity)
        .animation(.easeInOut(duration: 0.15), value: tab)

        InspectorActions(torrent: torrent)
          .padding(.horizontal, 14)
          // On the same line as the bar over the list.
          .padding(.bottom, 12)
          .padding(.top, 6)
          .task(id: torrent.id) {
            // Refresh only while the panel is on screen for this transfer.
            while !Task.isCancelled {
              details = await store.details(for: torrent.id)
              try? await Task.sleep(for: .seconds(1))
            }
          }
      } else if store.selection.count > 1 {
        MultipleSelectionSummary(torrents: store.selectedTorrents)
      } else {
        InspectorEmptyState()
      }
    }
    .frame(maxHeight: .infinity, alignment: .top)
    .clipShape(PanelMetrics.panelShape)
    .raisedGlass(in: PanelMetrics.panelShape)
  }
}

/// The inspector's title and close button, shown in the toolbar row above the panel's content.
struct InspectorToolbarHeader: View {
  let close: () -> Void

  var body: some View {
    HStack {
      Text("Inspector")
        .font(.headline)
      Spacer()
      PanelCloseButton(title: "Close Inspector", action: close)
        .help("Hide the inspector")
    }
    // The title lines up with the panel's content, and the button sits the same distance from
    // the panel's top and trailing edges.
    .padding(.leading, 24)
    .padding(.trailing, PanelMetrics.margin + 3)
    .offset(y: PanelMetrics.margin - 7)
  }
}

/// The round close button in the corner of a floating panel.
struct PanelCloseButton: View {
  let title: LocalizedStringKey
  let action: () -> Void

  var body: some View {
    Button(action: action) {
      Image(systemName: "xmark")
        .font(.system(size: 12, weight: .semibold))
        .frame(width: 26, height: 26)
        .contentShape(.circle)
    }
    .buttonStyle(.plain)
    .glassEffect(.regular.interactive(), in: .circle)
    .accessibilityLabel(title)
  }
}

/// Shown when the inspector is open but nothing is selected.
private struct InspectorEmptyState: View {
  @Environment(TorrentStore.self) private var store

  var body: some View {
    VStack(spacing: 0) {
      Spacer()
      VStack(spacing: 12) {
        Image(systemName: "sidebar.trailing")
          .font(.system(size: 34, weight: .light))
          .foregroundStyle(.tertiary)
        Text("No Selection")
          .font(.title3.weight(.semibold))
        Text("Select a transfer to see its files, peers, trackers and activity.")
          .font(.callout)
          .foregroundStyle(.secondary)
          .multilineTextAlignment(.center)
        if let first = store.visibleTorrents.first {
          Button("Inspect “\(first.name)”") { store.selection = [first.id] }
            .buttonStyle(.glass)
            .lineLimit(1)
            .padding(.top, 6)
        }
      }
      .padding(.horizontal, 28)
      Spacer()
      Spacer()
    }
  }
}

/// A ring showing progress, with the percentage inside.
struct ProgressRing: View {
  let value: Double
  let tint: Color
  var lineWidth: CGFloat = 5
  @Environment(\.accessibilityReduceMotion) private var reduceMotion

  var body: some View {
    ZStack {
      Circle()
        .stroke(.quaternary, lineWidth: lineWidth)
      Circle()
        .trim(from: 0, to: min(max(value, 0), 1))
        .stroke(tint, style: StrokeStyle(lineWidth: lineWidth, lineCap: .round))
        .rotationEffect(.degrees(-90))
        .animation(reduceMotion ? nil : .smooth(duration: 0.6), value: value)
      Text(Format.percent(value))
        .font(.system(.callout, design: .rounded, weight: .semibold))
        .monospacedDigit()
        .minimumScaleFactor(0.6)
        .contentTransition(.numericText())
    }
    .accessibilityElement(children: .ignore)
    .accessibilityLabel("Progress")
    .accessibilityValue(Format.percent(value))
  }
}

private struct InspectorHeader: View {
  let torrent: TorrentSnapshot

  var body: some View {
    let value = torrent.activity == .checking ? (torrent.checkProgress ?? 0) : torrent.progress
    VStack(alignment: .leading, spacing: 14) {
      HStack(alignment: .top, spacing: 14) {
        ProgressRing(value: value, tint: TransferStatusText.tint(torrent.activity))
          .frame(width: 58, height: 58)
        VStack(alignment: .leading, spacing: 4) {
          Text(torrent.name)
            .font(.headline)
            .lineLimit(3)
            .textSelection(.enabled)
          Label(TransferStatusText.describe(torrent), systemImage: TransferStatusText.symbol(torrent.activity))
            .font(.subheadline)
            .foregroundStyle(torrent.activity == .error ? .red : .secondary)
            .lineLimit(2)
        }
        Spacer(minLength: 0)
      }
      Grid(alignment: .leading, horizontalSpacing: 16, verticalSpacing: 10) {
        GridRow {
          InspectorStat(title: "Download", value: Format.rate(torrent.downloadRate, idle: "—"), symbol: "arrow.down", tint: .accentColor)
          InspectorStat(title: "Upload", value: Format.rate(torrent.uploadRate, idle: "—"), symbol: "arrow.up", tint: Color.upload)
        }
        GridRow {
          InspectorStat(title: torrent.isComplete ? "Uploaded" : "Remaining", value: torrent.isComplete ? Format.bytes(torrent.uploadedTotal) : Format.eta(torrent.eta))
          InspectorStat(title: "Ratio", value: Format.ratio(torrent.ratio))
        }
        GridRow {
          InspectorStat(title: "Size", value: torrent.hasMetadata ? Format.bytes(torrent.wantedSize) : "—")
          InspectorStat(title: "Peers", value: seedsAndPeers)
        }
      }
    }
  }

  private var seedsAndPeers: String {
    [String(localized: "\(torrent.connectedSeeds) seeds"), String(localized: "\(torrent.connectedPeers) peers")].joined(separator: " · ")
  }
}

private struct InspectorStat: View {
  let title: LocalizedStringKey
  let value: String
  var symbol: String?
  var tint: Color = .secondary

  var body: some View {
    VStack(alignment: .leading, spacing: 2) {
      Text(title)
        .font(.caption)
        .foregroundStyle(.secondary)
      HStack(spacing: 3) {
        if let symbol {
          Image(systemName: symbol)
            .font(.caption.weight(.bold))
            .foregroundStyle(tint)
        }
        Text(value)
          .font(.callout.weight(.medium))
          .monospacedDigit()
          .lineLimit(1)
          .contentTransition(.numericText())
      }
    }
    .frame(maxWidth: .infinity, alignment: .leading)
    .accessibilityElement(children: .combine)
  }
}

/// Only the icon, in the same room whatever its shape, so that buttons beside each other are the same size.
private struct EvenIcon: LabelStyle {
  static let size: CGFloat = 20

  func makeBody(configuration: Configuration) -> some View { configuration.icon.frame(width: Self.size, height: Self.size) }
}

/// Primary actions for the inspected transfer, grouped on glass.
private struct InspectorActions: View {
  @Environment(TorrentStore.self) private var store
  let torrent: TorrentSnapshot

  var body: some View {
    let inactive = [.paused, .stopped, .error].contains(torrent.activity)
    // A server's transfers that this device may only look at get no buttons that change them.
    let canControl = store.canControlShown
    GlassEffectContainer(spacing: 8) {
      HStack(spacing: 8) {
        Button {
          if inactive { store.resume([torrent.id]) } else { store.pause([torrent.id]) }
        } label: {
          Label(inactive ? "Resume" : "Pause", systemImage: inactive ? "play.fill" : "pause.fill")
            .frame(maxWidth: .infinity, minHeight: EvenIcon.size)
        }
        .buttonStyle(.glassProminent)
        .disabled(!canControl)
        Group {
          RevealButton(ids: [torrent.id])
          if torrent.destination == nil {
            Button("Verify Local Data", systemImage: "checkmark.circle") { store.recheck([torrent.id]) }
              .help("Verify local data")
              .disabled(!canControl)
            CheckButtons(ids: [torrent.id])
              .disabled(!canControl)
          } else {
            Button("Check Files in the Cloud", systemImage: "checkmark.icloud") { store.recheck([torrent.id]) }
              .help("Check files in the cloud")
              .disabled(!canControl)
          }
          Button("Remove", systemImage: "trash", role: .destructive) { store.requestRemoval([torrent.id], deleteData: false) }
            .help("Remove transfer")
            .disabled(!canControl)
        }
        .labelStyle(EvenIcon())
        .buttonStyle(.glass)
      }
      .controlSize(.large)
    }
  }
}

private struct MultipleSelectionSummary: View {
  @Environment(TorrentStore.self) private var store
  let torrents: [TorrentSnapshot]

  var body: some View {
    let size = torrents.reduce(Int64(0)) { $0 + $1.wantedSize }
    let done = torrents.reduce(Int64(0)) { $0 + $1.completedSize }
    let ids = torrents.map(\.id)
    VStack(alignment: .leading, spacing: 16) {
      HStack(alignment: .top) {
        ProgressRing(value: size > 0 ? Double(done) / Double(size) : 0, tint: .accentColor)
          .frame(width: 58, height: 58)
        VStack(alignment: .leading, spacing: 4) {
          Text("\(torrents.count) Transfers")
            .font(.headline)
          Text("\(Format.bytes(done)) of \(Format.bytes(size))")
            .font(.subheadline)
            .foregroundStyle(.secondary)
        }
        .padding(.leading, 8)
        Spacer()
      }
      Grid(alignment: .leading, horizontalSpacing: 16, verticalSpacing: 10) {
        GridRow {
          InspectorStat(title: "Download", value: Format.rate(torrents.reduce(0) { $0 + $1.downloadRate }, idle: "—"), symbol: "arrow.down", tint: .accentColor)
          InspectorStat(title: "Upload", value: Format.rate(torrents.reduce(0) { $0 + $1.uploadRate }, idle: "—"), symbol: "arrow.up", tint: Color.upload)
        }
      }
      VStack(alignment: .leading, spacing: 8) {
        ForEach(torrents.prefix(8)) { torrent in
          HStack(spacing: 8) {
            StateSymbol(activity: torrent.activity)
            Text(torrent.name).lineLimit(1).truncationMode(.middle)
            Spacer()
            Text(Format.percent(torrent.progress)).monospacedDigit().foregroundStyle(.secondary)
          }
          .font(.callout)
        }
        if torrents.count > 8 {
          Text("and \(torrents.count - 8) more")
            .font(.caption)
            .foregroundStyle(.secondary)
        }
      }
      Spacer()
      GlassEffectContainer(spacing: 8) {
        HStack(spacing: 8) {
          Button("Resume", systemImage: "play.fill") { store.resume(ids) }
            .frame(maxWidth: .infinity)
          Button("Pause", systemImage: "pause.fill") { store.pause(ids) }
            .frame(maxWidth: .infinity)
        }
        .buttonStyle(.glass)
        .controlSize(.large)
        // A server's transfers that this device may only look at get no buttons that change them.
        .disabled(!store.canControlShown)
      }
    }
    .padding(18)
  }
}

// MARK: - General

struct GeneralTab: View {
  @Environment(TorrentStore.self) private var store
  let torrent: TorrentSnapshot
  let details: TorrentDetails

  @State private var limitDownload = false
  @State private var limitUpload = false
  @State private var downloadKB = 1_000
  @State private var uploadKB = 100
  @State private var stopsAtRatio = false
  @State private var ratio = 2.0
  @State private var stopsAfterTime = false
  @State private var hours = 24

  var body: some View {
    Form {
      Section("Transfer") {
        LabeledContent("Size", value: torrent.hasMetadata ? Format.bytes(torrent.wantedSize) : String(localized: "Unknown"))
        if torrent.totalSize != torrent.wantedSize, torrent.hasMetadata {
          LabeledContent("Total Size", value: Format.bytes(torrent.totalSize))
        }
        LabeledContent("Downloaded", value: Format.bytes(torrent.downloadedTotal))
        LabeledContent("Uploaded", value: Format.bytes(torrent.uploadedTotal))
        LabeledContent("Availability", value: torrent.availability.formatted(.number.precision(.fractionLength(2))))
        // The upload half of a transfer to the cloud.
        if let sending = torrent.sending { LabeledContent("Upload to the cloud") { SendingLine(sending: sending) } }
        // What it shares, from this device and from the cloud.
        if let seeding = torrent.cloudSeeding { LabeledContent("Shared with others", value: CloudSeedingLine.details(seeding)) }
        if details.wastedBytes > 0 {
          LabeledContent("Wasted", value: String(localized: "\(Format.bytes(details.wastedBytes)) (\(details.hashFailures) failed pieces)"))
        }
      }

      Section("Location") {
        LabeledContent("Save To") {
          Button {
            store.revealInFinder([torrent.id])
          } label: {
            Text(torrent.cloud.map { store.cloud?.title(of: $0) ?? "" } ?? (torrent.savePath as NSString).abbreviatingWithTildeInPath)
              .lineLimit(1)
              .truncationMode(.middle)
          }
          .buttonStyle(.link)
          // A server's files are on the server, where this Mac's Finder can't show them.
          .disabled(store.remote != nil)
          .help(
            store.remote.map { String(localized: "The files are on “\($0.name)”.") }
              ?? (torrent.destination == nil ? String(localized: "Show in Finder") : String(localized: "Show in Cloud Storage")))
        }
        LabeledContent("Added", value: torrent.addedDate.formatted(date: .abbreviated, time: .shortened))
        if let completed = torrent.completedDate {
          LabeledContent("Completed", value: completed.formatted(date: .abbreviated, time: .shortened))
        }
      }

      Section("Options") {
        // Its category, and what that does once it's finished: InspectorCategoryRows.swift.
        InspectorCategoryRows(torrent: torrent)
        Picker("Priority", selection: Binding(get: { torrent.priority }, set: { store.setPriority([torrent.id], $0) })) {
          ForEach(TransferPriority.ordered) { Text($0.title).tag($0) }
        }
        Toggle("Download Sequentially", isOn: Binding(get: { torrent.isSequential }, set: { store.setSequential([torrent.id], $0) }))
        Toggle("Limit Download Speed", isOn: $limitDownload)
        if limitDownload {
          TextField("Download Limit", value: $downloadKB, format: .number)
            .textFieldStyle(.roundedBorder)
            .overlay(alignment: .trailing) { Text("KB/s").foregroundStyle(.secondary).padding(.trailing, 6) }
        }
        Toggle("Limit Upload Speed", isOn: $limitUpload)
        if limitUpload {
          TextField("Upload Limit", value: $uploadKB, format: .number)
            .textFieldStyle(.roundedBorder)
            .overlay(alignment: .trailing) { Text("KB/s").foregroundStyle(.secondary).padding(.trailing, 6) }
        }
        Toggle("Stop Seeding at Ratio", isOn: $stopsAtRatio)
        if stopsAtRatio {
          LabeledContent("Ratio") {
            TextField("Ratio", value: Binding(get: { ratio }, set: { ratio = min(max($0, 0.1), 1_000) }), format: .number.precision(.fractionLength(1...2)))
              .labelsHidden()
              .multilineTextAlignment(.trailing)
              .frame(width: 70)
          }
        }
        Toggle("Stop Seeding After a Time", isOn: $stopsAfterTime)
        if stopsAfterTime {
          Stepper(value: $hours, in: 1...Self.mostHours) {
            HStack {
              Text("Seeding Time")
              Spacer()
              Text("\(hours) hours").foregroundStyle(.secondary).monospacedDigit()
            }
          }
        }
      }
      // A server's transfers that this device may only look at get no controls that change them.
      .disabled(!store.canControlShown)
      .onAppear(perform: load)
      .onChange(of: torrent.id) { load() }
      .onChange(of: [limitDownload, limitUpload]) { applyLimits() }
      .onChange(of: [downloadKB, uploadKB]) { applyLimits() }
      .onChange(of: [stopsAtRatio, stopsAfterTime]) { applyGoals() }
      .onChange(of: ratio) { applyGoals() }
      .onChange(of: hours) { applyGoals() }

      Section("Identity") {
        if let v1 = torrent.infoHashV1 { HashRow(title: "Info Hash v1", value: v1) }
        if let v2 = torrent.infoHashV2 { HashRow(title: "Info Hash v2", value: v2) }
        if let version = torrent.version {
          LabeledContent("Format", value: version == .hybrid ? String(localized: "Hybrid (v1 + v2)") : version.rawValue.uppercased())
        }
        if let length = details.pieceLength, let pieces = details.pieces {
          LabeledContent("Pieces", value: "\(pieces.pieceCount.formatted()) × \(Format.bytes(Int64(length)))")
        }
        LabeledContent("Privacy", value: torrent.isPrivate ? String(localized: "Private") : String(localized: "Public"))
        if let comment = details.comment, !comment.isEmpty {
          LabeledContent("Comment") { Text(comment).textSelection(.enabled) }
        }
        if let creator = details.createdBy { LabeledContent("Created By", value: creator) }
        if let date = details.creationDate { LabeledContent("Created", value: date.formatted(date: .abbreviated, time: .omitted)) }
      }
    }
    .formStyle(.grouped)
    .scrollContentBackground(.hidden)
  }

  private func load() {
    limitDownload = torrent.downloadLimit != nil
    limitUpload = torrent.uploadLimit != nil
    downloadKB = (torrent.downloadLimit ?? 1_024_000) / 1024
    uploadKB = (torrent.uploadLimit ?? 102_400) / 1024
    stopsAtRatio = torrent.ratioLimit != nil
    ratio = torrent.ratioLimit ?? 2
    stopsAfterTime = torrent.seedTimeLimitMinutes != nil
    hours = Self.wholeHours(torrent.seedTimeLimitMinutes ?? 24 * 60)
  }

  /// A year, as when many transfers are edited at once.
  private static let mostHours = 24 * 365

  private static func wholeHours(_ minutes: Int) -> Int { min(max(minutes / 60, 1), mostHours) }

  /// What a person may type, about a terabyte a second, so that the bytes can't overflow.
  private static let largestLimitKB = 1_000_000_000

  private func applyLimits() {
    guard store.canControlShown else { return }
    let down = limitDownload ? min(max(downloadKB, 1), Self.largestLimitKB) * 1024 : nil
    let up = limitUpload ? min(max(uploadKB, 1), Self.largestLimitKB) * 1024 : nil
    guard down != torrent.downloadLimit || up != torrent.uploadLimit else { return }
    store.setLimits(torrent.id, download: down, upload: up)
  }

  private func applyGoals() {
    guard store.canControlShown else { return }
    // A goal that isn't a whole number of hours stays as it is until the hours are changed.
    let kept = torrent.seedTimeLimitMinutes.flatMap { Self.wholeHours($0) == hours ? $0 : nil }
    let ratio = stopsAtRatio ? ratio : nil, minutes = stopsAfterTime ? kept ?? hours * 60 : nil
    guard ratio != torrent.ratioLimit || minutes != torrent.seedTimeLimitMinutes else { return }
    store.setSeedingGoals(torrent.id, ratio: ratio, minutes: minutes)
  }
}

private struct HashRow: View {
  let title: LocalizedStringKey
  let value: String

  var body: some View {
    LabeledContent(title) {
      HStack(spacing: 4) {
        Text(value)
          .font(.caption.monospaced())
          .lineLimit(1)
          .truncationMode(.middle)
          .textSelection(.enabled)
        Button("Copy", systemImage: "document.on.document") {
          NSPasteboard.general.clearContents()
          NSPasteboard.general.setString(value, forType: .string)
        }
        .labelStyle(.iconOnly)
        .buttonStyle(.borderless)
        .help("Copy \(Text(title))")
      }
    }
  }
}
