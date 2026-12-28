import MediaKit
import SwiftUI

/// Videos and music from web pages: a place to paste links, and everything downloaded so far.
struct MediaScreen: View {
  @Environment(MediaStore.self) private var media
  @Environment(Navigator.self) private var navigator
  @State private var lookup = LinkLookup()
  @State private var search = ""
  @State private var openRow: String?
  @State private var wide: Halves?

  var body: some View {
    // Where the display is wide and folds, the links are on one side and what came of them is on the other.
    let halves = search.isEmpty && !media.items.isEmpty ? wide : nil
    let sides = halves.map { AnyLayout(HStackLayout(alignment: .top, spacing: $0.gap)) } ?? AnyLayout(VStackLayout(spacing: Metrics.cardSpacing))
    // What's found takes both sides.
    let found = search.isEmpty ? nil : wide?.columns()
    let items = media.items.filter {
      search.isEmpty || $0.title.localizedStandardContains(search) || $0.author?.localizedStandardContains(search) == true
    }
    NavigationStack {
      ScrollView {
        sides {
          if search.isEmpty { MediaComposer(isWelcoming: media.items.isEmpty, lookup: lookup).frame(width: halves?.leading) }
          if !media.items.isEmpty {
            VStack(spacing: Metrics.cardSpacing) {
              SideBySide(spacing: 4) {
                GroupTitle("Downloads")
                if media.items.contains(where: { $0.state == .finished }) {
                  Button {
                    Motion.run { media.removeFinished() }
                  } label: {
                    Text("Clear Finished").fingerSized()
                  }
                  .font(.subheadline)
                  .fixedSize()
                }
              }
              .padding(.trailing, 4)
              .frame(minHeight: 32)
              if items.isEmpty { ContentUnavailableView.search(text: search) }
              // As many beside each other as fit: one on a phone, two or three on an iPad.
              LazyVGrid(columns: found ?? [GridItem(.adaptive(minimum: 320), spacing: Metrics.cardSpacing, alignment: .top)], spacing: Metrics.cardSpacing) {
                ForEach(items) { item in
                  MediaRow(item: item, openRow: $openRow)
                    .transition(Motion.isReduced ? .opacity : .scale(scale: 0.9).combined(with: .opacity))
                }
              }
            }
            .frame(width: halves?.trailing)
          }
        }
        .padding(.horizontal, Metrics.margin)
        .padding(.bottom, lookup.links.isEmpty ? Metrics.addButtonRoom : Metrics.margin)
        .frame(maxWidth: .infinity)
        .moves(with: items.map(\.id))
      }
      .scrollDismissesKeyboard(.interactively)
      .onScrollPhaseChange { _, phase in if phase == .interacting { openRow = nil } }
      .onGeometryChange(for: Halves?.self) { $0.halves() } action: { wide = $0 }
      .softBottomEdge()
      .onCanvas()
      // Out of the way while there are choices to make.
      .overlay { if lookup.links.isEmpty { AddMenu() } }
      .tabTitle(AppTab.media.title)
      .searchField($search, prompt: "Search", isShown: !media.items.isEmpty)
    }
  }
}

private struct MediaRow: View {
  @Environment(MediaStore.self) private var media
  @Environment(Navigator.self) private var navigator
  let item: MediaItem
  @Binding var openRow: String?
  @Environment(\.dynamicTypeSize) private var typeSize

  var body: some View {
    SwipeRow(id: item.id, openRow: $openRow, leading: leading, trailing: trailing) {
      Button(action: tap) {
        HStack(spacing: 12) {
          MediaThumbnail(address: item.thumbnail, file: item.fileURL, isAudio: item.options.kind == .audio, width: 116)
            .overlay {
              if canPlay {
                Image(systemName: "play.fill")
                  .font(.system(size: 15, weight: .bold))
                  .foregroundStyle(.white)
                  .frame(width: 36, height: 36)
                  .background(.black.opacity(0.45), in: .circle)
              }
            }
          VStack(alignment: .leading, spacing: 4) {
            Text(item.title).font(.subheadline.weight(.semibold)).lineLimit(typeSize.isAccessibilitySize ? 4 : 2).multilineTextAlignment(.leading)
            if item.isActive || item.state == .paused {
              ProgressBar(value: item.fraction ?? 0, tint: item.state == .paused ? .secondary : item.state == .converting ? .checking : .download, height: 5)
                .animation(Motion.isReduced ? nil : .smooth(duration: 0.6), value: item.fraction)
            }
            Text(MediaStatus.describe(item))
              .font(.caption)
              .foregroundStyle(item.state == .failed ? AnyShapeStyle(.red) : AnyShapeStyle(.secondary))
              .monospacedDigit()
              .lineLimit(typeSize.isAccessibilitySize ? 6 : item.state == .failed ? 3 : 2)
              .multilineTextAlignment(.leading)
          }
          Spacer(minLength: 0)
        }
        .padding(12)
        .card(radius: 22)
      }
      .buttonStyle(.press)
      .contextMenu { menu }
      .accessibilityElement(children: .combine)
    }
  }

  private var canPlay: Bool { item.state == .finished || (item.state != .failed && (item.stream != nil || item.lookup == nil)) }

  private func tap() {
    if openRow != nil { return openRow = nil }
    if canPlay { play() } else if item.state == .failed { resume() }
  }

  private func play() {
    navigator.player = StreamRequest(media: item)
  }

  private func resume() {
    Haptics.play(.tick)
    media.resume(item.id)
  }

  private var leading: [SwipeAction] {
    if item.isActive { return [SwipeAction(id: "pause", title: String(localized: "Pause"), symbol: "pause", tint: .orange) { media.pause(item.id) }] }
    if item.state == .paused || item.state == .failed {
      let isRetry = item.state == .failed
      return [
        SwipeAction(
          id: "resume", title: isRetry ? String(localized: "Try Again") : String(localized: "Resume"), symbol: isRetry ? "arrow.clockwise" : "play",
          tint: .upload, perform: resume)
      ]
    }
    return [SwipeAction(id: "files", title: String(localized: "Files"), symbol: "folder", tint: .download) { media.reveal(item) }]
  }

  private var trailing: [SwipeAction] {
    [SwipeAction(id: "remove", title: String(localized: "Remove"), symbol: "xmark", tint: .red) { Motion.run { media.remove(item.id) } }]
  }

  @ViewBuilder private var menu: some View {
    if canPlay { Button(item.state == .finished ? "Play" : "Play Now", systemImage: "play", action: play) }
    if item.isActive { Button("Pause", systemImage: "pause") { media.pause(item.id) } }
    if item.state == .paused || item.state == .failed {
      Button(item.state == .failed ? "Try Again" : "Resume", systemImage: item.state == .failed ? "arrow.clockwise" : "play", action: resume)
    }
    if item.state == .finished {
      if let url = item.fileURL, item.cloud == nil {
        Button("Share…", systemImage: "square.and.arrow.up") { ShareSheet.present([url]) }
        Button("Open With", systemImage: "arrow.up.forward.app") { OpenIn.present(url) }
      }
      Button(item.cloud == nil ? "Show in Files" : "Show in Cloud Storage", systemImage: item.cloud == nil ? "folder" : "externaldrive.badge.icloud") {
        media.reveal(item)
      }
    }
    Section {
      Button("Copy Link", systemImage: "link") {
        UIPasteboard.general.string = item.url
        Haptics.play(.success)
        navigator.say(String(localized: "Copied"), symbol: "link")
      }
      if let url = URL(string: item.url) { Button("Open in Browser", systemImage: "safari") { UIApplication.shared.open(url) } }
    }
    Section { Button("Remove from List", systemImage: "xmark", role: .destructive) { Motion.run { media.remove(item.id) } } }
  }
}

/// The system's list of apps that can open a file.
@MainActor
final class OpenIn: NSObject, UIDocumentInteractionControllerDelegate {
  private static var current: UIDocumentInteractionController?

  static func present(_ url: URL) {
    guard let view = UIApplication.shared.connectedScenes.compactMap({ ($0 as? UIWindowScene)?.keyWindow }).first else { return }
    let controller = UIDocumentInteractionController(url: url)
    current = controller
    if !controller.presentOpenInMenu(from: CGRect(x: view.bounds.midX, y: view.bounds.maxY - 80, width: 1, height: 1), in: view, animated: true) {
      ShareSheet.present([url])
    }
  }
}
