import SwiftUI
import TorrentEngine

struct GeneralPart: View {
  @Environment(AppModel.self) private var app
  @Environment(TorrentStore.self) private var store
  let torrent: TorrentSnapshot
  let details: TorrentDetails

  @State private var limitsDownload = false
  @State private var limitsUpload = false
  @State private var downloadKB = 1_000
  @State private var uploadKB = 100
  @State private var stopsAtRatio = false
  @State private var ratio = 2.0
  @State private var stopsAfterTime = false
  @State private var hours = 24

  var body: some View {
    VStack(spacing: 24) {
      // Why it waits, and what can be done about it: WaitLine.swift.
      if let reason = torrent.waitReason { WaitingCard(torrent: torrent, reason: reason) }
      transfer
      options
      location
      identity
    }
    .onAppear(perform: load)
    .onChange(of: [limitsDownload, limitsUpload]) { applyLimits() }
    .onChange(of: [downloadKB, uploadKB]) { applyLimits() }
    .onChange(of: [stopsAtRatio, stopsAfterTime]) { applyGoals() }
    .onChange(of: ratio) { applyGoals() }
    .onChange(of: hours) { applyGoals() }
  }

  private var transfer: some View {
    InfoCard(title: "Transfer") {
      InfoRow("Size", torrent.hasMetadata ? Format.bytes(torrent.wantedSize) : String(localized: "Unknown"))
      if torrent.totalSize != torrent.wantedSize, torrent.hasMetadata { InfoRow("Total Size", Format.bytes(torrent.totalSize)) }
      InfoRow("Downloaded", Format.bytes(torrent.downloadedTotal))
      InfoRow("Uploaded", Format.bytes(torrent.uploadedTotal))
      InfoRow("Ratio", Format.ratio(torrent.ratio))
      // The upload half of a transfer to the cloud.
      if let sending = torrent.sending {
        VStack(alignment: .leading, spacing: 8) {
          // The line says it to VoiceOver itself.
          Text("Upload to the cloud").accessibilityHidden(true)
          SendingLine(sending: sending)
        }
      }
      // What it shares, from this device and from the cloud.
      if let seeding = torrent.cloudSeeding { InfoRow("Shared with others", CloudSeedingLine.details(seeding)) }
      InfoRow("Availability", torrent.availability.formatted(.number.precision(.fractionLength(2))))
      if details.wastedBytes > 0 {
        InfoRow("Wasted", String(localized: "\(Format.bytes(details.wastedBytes)) (\(details.hashFailures) failed pieces)"))
      }
    }
  }

  private var options: some View {
    InfoCard(title: "Options") {
      HStack {
        Text("Priority")
        Spacer()
        Menu {
          Picker("Priority", selection: Binding(get: { torrent.priority }, set: { store.setPriority([torrent.id], $0) })) {
            ForEach(TransferPriority.ordered) { Label($0.title, systemImage: $0.symbol).tag($0) }
          }
        } label: {
          choice(torrent.priority.title)
        }
        .accessibilityLabel("Priority")
        .accessibilityValue(torrent.priority.title)
      }
      HStack {
        Text("Labels")
        Spacer()
        Menu {
          LabelChoices(ids: [torrent.id])
        } label: {
          choice(labels)
        }
        .accessibilityLabel("Labels")
        .accessibilityValue(labels)
      }
      TransferCategoryRow(torrent: torrent)
      Toggle("Download Sequentially", isOn: Binding(get: { torrent.isSequential }, set: { store.setSequential([torrent.id], $0) }))
      Toggle("Limit Download Speed", isOn: $limitsDownload.animation(Motion.considerate(Motion.regular)))
      if limitsDownload { KilobyteRow(title: "Download Limit", value: $downloadKB) }
      Toggle("Limit Upload Speed", isOn: $limitsUpload.animation(Motion.considerate(Motion.regular)))
      if limitsUpload { KilobyteRow(title: "Upload Limit", value: $uploadKB) }
      Toggle("Stop Seeding at Ratio", isOn: $stopsAtRatio.animation(Motion.considerate(Motion.regular)))
      if stopsAtRatio {
        Stepper(value: $ratio.felt, in: 0.1...20, step: 0.1) { InfoRow("Ratio", ratio.formatted(.number.precision(.fractionLength(1)))) }
      }
      Toggle("Stop Seeding After a Time", isOn: $stopsAfterTime.animation(Motion.considerate(Motion.regular)))
      if stopsAfterTime { Stepper("\(hours) hours", value: $hours.felt, in: 1...720) }
    }
    // A server's transfer that this device may only look at shows its options without changing them.
    .disabled(!store.canControlShown)
  }

  private var labels: String { torrent.labels.isEmpty ? String(localized: "None") : torrent.labels.joined(separator: ", ") }

  /// What's chosen in a menu. It can be hit in all of its row's height.
  private func choice(_ text: String) -> some View {
    HStack(spacing: 4) {
      Text(text).lineLimit(1)
      Image(systemName: "chevron.up.chevron.down").imageScale(.small)
    }
    .contentShape(.rect.inset(by: -12))
  }

  private var location: some View {
    InfoCard(title: "Location") {
      Button { store.revealInFinder([torrent.id]) } label: {
        HStack {
          Text("Save To").foregroundStyle(Color.primary)
          Spacer(minLength: 12)
          // A server's cloud connections are in its copy of the store.
          Text(torrent.cloud.map { (store.servers?.mirror?.cloud ?? store.cloud)?.title(of: $0) ?? "" } ?? FilesApp.name(of: URL(filePath: torrent.savePath)))
            .lineLimit(1)
            .truncationMode(.middle)
          Image(systemName: "arrow.up.forward").imageScale(.small)
        }
      }
      .disabled(store.remote != nil)
      if torrent.destination == nil {
        Button("Move Files To…") { store.chooseDestination(for: [torrent.id]) }.frame(maxWidth: .infinity, alignment: .leading)
          .disabled(!store.canControlShown)
      }
      InfoRow("Added", torrent.addedDate.formatted(date: .abbreviated, time: .shortened))
      if let completed = torrent.completedDate { InfoRow("Completed", completed.formatted(date: .abbreviated, time: .shortened)) }
    }
  }

  private var identity: some View {
    InfoCard(title: "Identity") {
      if let v1 = torrent.infoHashV1 { HashRow(title: "Info Hash v1", value: v1) }
      if let v2 = torrent.infoHashV2 { HashRow(title: "Info Hash v2", value: v2) }
      if let version = torrent.version {
        InfoRow("Format", version == .hybrid ? String(localized: "Hybrid (v1 + v2)") : version.rawValue.uppercased())
      }
      if let length = details.pieceLength, let pieces = details.pieces {
        InfoRow("Pieces", "\(pieces.pieceCount.formatted()) × \(Format.bytes(Int64(length)))")
      }
      InfoRow("Privacy", torrent.isPrivate ? String(localized: "Private") : String(localized: "Public"))
      if let comment = details.comment, !comment.isEmpty { InfoRow("Comment", comment) }
      if let creator = details.createdBy { InfoRow("Created By", creator) }
      if let date = details.creationDate { InfoRow("Created", date.formatted(date: .abbreviated, time: .omitted)) }
    }
  }

  private func load() {
    limitsDownload = torrent.downloadLimit != nil
    limitsUpload = torrent.uploadLimit != nil
    downloadKB = (torrent.downloadLimit ?? 1_024_000) / 1024
    uploadKB = (torrent.uploadLimit ?? 102_400) / 1024
    stopsAtRatio = torrent.ratioLimit != nil
    ratio = torrent.ratioLimit ?? 2
    stopsAfterTime = torrent.seedTimeLimitMinutes != nil
    hours = min(max((torrent.seedTimeLimitMinutes ?? 24 * 60) / 60, 1), 720)
  }

  private func applyLimits() {
    let down = limitsDownload ? max(downloadKB, 1) * 1024 : nil, up = limitsUpload ? max(uploadKB, 1) * 1024 : nil
    guard down != torrent.downloadLimit || up != torrent.uploadLimit else { return }
    store.setLimits(torrent.id, download: down, upload: up)
  }

  private func applyGoals() {
    // A goal that isn't a whole number of hours stays as it is until the hours are changed.
    let kept = torrent.seedTimeLimitMinutes.flatMap { min(max($0 / 60, 1), 720) == hours ? $0 : nil }
    let ratio = stopsAtRatio ? ratio : nil, minutes = stopsAfterTime ? kept ?? hours * 60 : nil
    guard ratio != torrent.ratioLimit || minutes != torrent.seedTimeLimitMinutes else { return }
    store.setSeedingGoals(torrent.id, ratio: ratio, minutes: minutes)
  }
}

/// Labels to turn on and off, and a way to make one.
struct LabelChoices: View {
  @Environment(TorrentStore.self) private var store
  let ids: [TorrentID]

  var body: some View {
    let chosen = store.torrents.filter { ids.contains($0.id) }
    ForEach(store.labels, id: \.name) { label in
      Toggle(
        label.name,
        isOn: Binding(
          get: { chosen.allSatisfy { $0.labels.contains(label.name) } },
          set: { store.setLabels(ids, adding: $0 ? label.name : nil, removing: $0 ? nil : label.name) }))
    }
    Divider()
    Button("New Label…", systemImage: "plus") { store.labelEditorTarget = ids }
  }
}

/// A speed in kilobytes per second: typed, or dragged on a slider that's finer for small numbers.
struct KilobyteRow: View {
  let title: LocalizedStringKey
  @Binding var value: Int
  @State private var lastTick = 0

  var body: some View {
    VStack(spacing: 4) {
      HStack {
        Text(title)
        Spacer()
        TextField(title, value: Binding(get: { value }, set: { value = max($0, 0) }), format: .number)
          .keyboardType(.numberPad)
          .multilineTextAlignment(.trailing)
          .monospacedDigit()
          .fixedSize()
        Text("KB/s").foregroundStyle(.secondary)
      }
      Slider(
        value: Binding(
          get: { log2(Double(min(max(value, 8), 131_072))) },
          set: { new in
            value = Self.rounded(pow(2, new))
            let tick = Int(new)
            // The system's slider has its own at either end.
            if tick != lastTick, new > 3, new < 17 { Haptics.play(.tick) }
            lastTick = tick
          }), in: 3...17
      )
      .accessibilityLabel(title)
      .accessibilityValue(Text(verbatim: value.formatted() + " " + String(localized: "KB/s")))
    }
  }

  private static func rounded(_ value: Double) -> Int {
    let step: Double = value < 100 ? 5 : value < 1_000 ? 25 : value < 10_000 ? 100 : 1_000
    return Int((value / step).rounded() * step)
  }
}

private struct HashRow: View {
  @Environment(Navigator.self) private var navigator
  let title: LocalizedStringKey
  let value: String

  var body: some View {
    Button {
      UIPasteboard.general.string = value
      Haptics.play(.success)
      navigator.say(String(localized: "Copied"), symbol: "document.on.document")
    } label: {
      HStack {
        Text(title).foregroundStyle(Color.primary).fixedSize()
        Spacer(minLength: 12)
        Text(value).font(.caption.monospaced()).lineLimit(1).truncationMode(.middle).foregroundStyle(.secondary)
        Image(systemName: "document.on.document").imageScale(.small)
      }
    }
    .accessibilityHint("Copies it")
  }
}
