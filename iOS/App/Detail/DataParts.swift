import Charts
import SwiftUI
import TorrentEngine

/// The torrent as a sheet of tiles. A finger on it says what's below.
struct PiecesPart: View {
  let torrent: TorrentSnapshot
  let pieces: PieceMapSnapshot?
  @State private var touched: Int?

  var body: some View {
    if let pieces, pieces.pieceCount > 0 {
      VStack(spacing: 12) {
        VStack(alignment: .leading, spacing: 12) {
          Text(touched.map { describe($0, pieces) } ?? "\(pieces.verifiedCount.formatted()) of \(pieces.pieceCount.formatted())")
            .font(.headline)
            .monospacedDigit()
            .contentTransition(.numericText())
          PieceMap(pieces: pieces, touched: $touched)
            .accessibilityLabel("Piece map")
            .accessibilityValue("\(pieces.verifiedCount) of \(pieces.pieceCount) pieces verified")
          HStack(spacing: 16) {
            swatch(.accentColor, "Verified")
            swatch(.accentColor.opacity(0.45), "Downloading")
            swatch(.secondary.opacity(0.25), "Missing")
          }
          .font(.caption)
        }
        .padding(16)
        .card()
        InfoCard {
          InfoRow("Verified", "\(pieces.verifiedCount.formatted()) of \(pieces.pieceCount.formatted())")
          InfoRow("Piece Size", Format.bytes(Int64(pieces.pieceLength)))
          InfoRow("In Progress", pieces.downloading.count.formatted())
          InfoRow("Availability", torrent.availability.formatted(.number.precision(.fractionLength(2))))
        }
      }
    } else {
      ContentUnavailableView("No Pieces Yet", systemImage: "square.grid.3x3.fill")
    }
  }

  private func describe(_ piece: Int, _ pieces: PieceMapSnapshot) -> String {
    let state =
      if pieces.have[piece] { String(localized: "Verified") }
      else if let part = pieces.downloading[piece] { Format.percent(part) }
      else { String(localized: "Missing") }
    return String(localized: "Piece \(piece + 1)") + " · " + state + " · " + String(localized: "\(Int(pieces.availability[piece])) copies")
  }

  private func swatch(_ color: Color, _ title: LocalizedStringKey) -> some View {
    HStack(spacing: 4) {
      RoundedRectangle(cornerRadius: 3).fill(color).frame(width: 12, height: 12)
      Text(title).foregroundStyle(.secondary)
    }
  }
}

/// Large torrents share a tile between several pieces, so each one stays big enough to see.
private struct PieceMap: View {
  let pieces: PieceMapSnapshot
  @Binding var touched: Int?
  @State private var width: CGFloat = 320
  private let most = 600
  private let tile: CGFloat = 12

  private var count: Int { min(pieces.pieceCount, most) }
  private var columns: Int { max(Int(width / tile), 1) }
  private var size: CGFloat { width / CGFloat(columns) }

  var body: some View {
    let rows = (count + columns - 1) / columns
    Canvas { context, _ in draw(context) }
      .frame(height: CGFloat(rows) * size)
      .onGeometryChange(for: CGFloat.self) { $0.size.width } action: { width = $0 }
      .contentShape(.rect)
      // A sideways or resting finger reads the tiles, while scrolling still works.
      .gesture(
        LongPressGesture(minimumDuration: 0.12).sequenced(before: DragGesture(minimumDistance: 0))
          .onChanged { if case .second(true, let drag?) = $0 { read(drag.location) } }
          .onEnded { _ in Motion.run(Motion.light) { touched = nil } })
  }

  private func read(_ point: CGPoint) {
    let column = min(max(Int(point.x / size), 0), columns - 1), row = max(Int(point.y / size), 0)
    let index = min(row * columns + column, count - 1)
    let piece = min(Int(Double(index) * Double(pieces.pieceCount) / Double(count)), pieces.pieceCount - 1)
    guard piece != touched else { return }
    Haptics.play(.tick)
    touched = piece
  }

  private func draw(_ context: GraphicsContext) {
    let perTile = Double(pieces.pieceCount) / Double(count), most = Double(max(pieces.availability.max() ?? 1, 1))
    for index in 0..<count {
      let start = Int(Double(index) * perTile), end = min(max(Int(Double(index + 1) * perTile), start + 1), pieces.pieceCount)
      var have = 0, isDownloading = false, available = 0.0
      for piece in start..<end {
        if pieces.have[piece] { have += 1 }
        isDownloading = isDownloading || pieces.downloading[piece] != nil
        available += Double(pieces.availability[piece])
      }
      let number = Double(end - start), fraction = Double(have) / number
      let isTouched = touched.map { (start..<end).contains($0) } ?? false
      let rect = CGRect(x: CGFloat(index % columns) * size, y: CGFloat(index / columns) * size, width: size - 2, height: size - 2)
        .insetBy(dx: isTouched ? -4 : 0, dy: isTouched ? -4 : 0)
      let path = Path(roundedRect: rect, cornerRadius: isTouched ? 5 : 3, style: .continuous)
      if fraction >= 1 {
        context.fill(path, with: .color(.accentColor))
      } else if isDownloading {
        context.fill(path, with: .color(.accentColor.opacity(0.45)))
      } else {
        context.fill(path, with: .color(.secondary.opacity(0.12 + 0.18 * min(available / number / most, 1))))
        if fraction > 0 {
          // Of the pieces in this tile some are there, so that much of it is filled.
          var part = context
          part.clip(to: path)
          part.fill(Path(CGRect(x: rect.minX, y: rect.maxY - rect.height * fraction, width: rect.width, height: rect.height * fraction)), with: .color(.accentColor))
        }
      }
      if isTouched { context.stroke(path, with: .color(.primary), lineWidth: 2) }
    }
  }
}

struct ActivityPart: View {
  let details: TorrentDetails
  @State private var chosen: Date?

  var body: some View {
    VStack(spacing: 16) {
      VStack(alignment: .leading, spacing: 12) {
        let sample = chosen.flatMap { date in details.speedHistory.min { abs($0.date.timeIntervalSince(date)) < abs($1.date.timeIntervalSince(date)) } }
        HStack {
          SpeedLabel(direction: .down, rate: sample?.download ?? details.snapshot.downloadRate)
          SpeedLabel(direction: .up, rate: sample?.upload ?? details.snapshot.uploadRate)
          Spacer()
          if let sample { Text(sample.date, format: .dateTime.hour().minute().second()).foregroundStyle(.secondary).monospacedDigit() }
        }
        .font(.subheadline.weight(.semibold))
        chart(sample)
      }
      .padding(16)
      .card()
      if !details.events.isEmpty {
        InfoCard(title: "Events") {
          ForEach(details.events) { event in
            HStack(alignment: .firstTextBaseline, spacing: 12) {
              Image(systemName: event.kind == .error ? "exclamationmark.triangle.fill" : event.kind == .warning ? "exclamationmark.triangle" : "circle.fill")
                .font(event.kind == .info ? .system(size: 6) : .caption)
                .foregroundStyle(event.kind == .error ? .red : event.kind == .warning ? .orange : .secondary)
                .frame(width: 16)
              VStack(alignment: .leading, spacing: 2) {
                Text(event.message).font(.subheadline)
                Text(event.date, format: .dateTime.hour().minute().second()).font(.caption).foregroundStyle(.tertiary)
              }
              Spacer(minLength: 0)
            }
            .accessibilityElement(children: .combine)
          }
        }
      }
    }
  }

  private func chart(_ chosenSample: SpeedSample?) -> some View {
    Chart {
      ForEach(details.speedHistory, id: \.date) { sample in
        AreaMark(x: .value("Time", sample.date), y: .value("Download", sample.download))
          .foregroundStyle(.linearGradient(colors: [.download.opacity(0.35), .download.opacity(0.02)], startPoint: .top, endPoint: .bottom))
          .interpolationMethod(.monotone)
        LineMark(x: .value("Time", sample.date), y: .value("Download", sample.download), series: .value("Direction", "Download"))
          .foregroundStyle(Color.download)
          .interpolationMethod(.monotone)
        LineMark(x: .value("Time", sample.date), y: .value("Upload", sample.upload), series: .value("Direction", "Upload"))
          .foregroundStyle(Color.upload)
          .interpolationMethod(.monotone)
      }
      if let chosenSample {
        RuleMark(x: .value("Time", chosenSample.date)).foregroundStyle(.secondary.opacity(0.5))
        PointMark(x: .value("Time", chosenSample.date), y: .value("Download", chosenSample.download)).foregroundStyle(Color.download)
        PointMark(x: .value("Time", chosenSample.date), y: .value("Upload", chosenSample.upload)).foregroundStyle(Color.upload)
      }
    }
    .chartXSelection(value: $chosen)
    .chartYAxis {
      AxisMarks(position: .trailing, values: .automatic(desiredCount: 4)) { value in
        AxisGridLine().foregroundStyle(.quaternary)
        AxisValueLabel { if let rate = value.as(Double.self) { Text(Format.compactRate(rate)) } }
      }
    }
    .chartXAxis(.hidden)
    .frame(height: 180)
    .accessibilityLabel("Speed over the last five minutes")
    .onChange(of: chosenSample?.date) { _, new in if new != nil { Haptics.play(.tick) } }
  }
}
