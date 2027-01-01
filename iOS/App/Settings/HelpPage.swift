import SwiftUI

struct HelpPage: View {
  var isSheet = false
  @Environment(\.dismiss) private var dismiss

  var body: some View {
    Form {
      section("Adding Transfers") {
        topic("document.badge.plus", "Torrent files", "Tap +, then Open Torrent File. You can also open or share one to Swirl from other apps.")
        topic("link.badge.plus", "Magnet links", "Tap a magnet link in Safari, or copy it and choose Paste Link.")
        topic("dot.radiowaves.up.forward", "RSS feeds", "Add a feed to follow new torrents as they’re published, and choose words that download by themselves.")
        topic("play.rectangle.on.rectangle", "Video and audio", "Paste a link in Downloads, then choose a format and quality.")
        topic("arrow.down.circle", "Files from the web", "Paste links to files in Downloads, also lists and numbered series like file[001-100].zip. A page’s files can be chosen by kind.")
        topic("square.and.arrow.up", "From other apps", "Choose Share in any app, and then Swirl. Videos, songs and links go to Downloads, where you choose what to do with them.")
      }
      section("While You’re Away") {
        topic("lock.iphone", "Lock Screen and Dynamic Island", "An icon fills from bottom to top as transfers download or upload. Touch and hold it to see each one and to pause.")
        topic("switch.2", "Control Center", "Add controls for alternative speeds, Pause All, Resume All and adding a copied link.")
        topic("moon.zzz", "In the background", "iOS lets a download that you started carry on for a while. If it stops one, it continues when you open Swirl.")
      }
      section("If Downloads Are Slow") {
        topic("tortoise", "Check for limits", "Make sure Alternative Speed Limits is off, and review Settings › Bandwidth.")
        topic("antenna.radiowaves.left.and.right", "Find more peers", "Touch and hold a transfer and choose Ask Trackers for More Peers.")
        topic("chevron.up.2", "Raise its priority", "Touch and hold a transfer and choose Priority to give it more of the available bandwidth.")
      }
      section("Your Files") {
        topic("folder", "Where they are", "Open the Files app and choose Swirl under On My iPhone or On My iPad.")
        topic("externaldrive.badge.icloud", "In the cloud", "Connect your own storage under Cloud, and choose it when you add a transfer.")
      }
      DiagnosticsSection()
    }
    .softBottomEdge()
    .canvasForm()
    .toolbar { if isSheet { ToolbarItem(placement: .confirmationAction) { Button("Done", systemImage: "checkmark") { dismiss() } } } }
    .barsOnTop(isSheet)
  }

  private func section(_ title: LocalizedStringKey, @ViewBuilder content: () -> some View) -> some View {
    Section(title) { content() }.listRowBackground(Color.cardFill)
  }

  private func topic(_ symbol: String, _ title: LocalizedStringKey, _ detail: LocalizedStringKey) -> some View {
    HStack(alignment: .top, spacing: 12) {
      Image(systemName: symbol).font(.title3).foregroundStyle(.tint).frame(width: 30)
      VStack(alignment: .leading, spacing: 4) {
        Text(title).fontWeight(.medium)
        Text(detail).font(.subheadline).foregroundStyle(.secondary)
      }
    }
    .padding(.vertical, 2)
    .accessibilityElement(children: .combine)
  }
}

/// The open-source projects inside Swirl, with their licences.
struct OpenSourcePage: View {
  private struct Project: Identifiable {
    var name: String, purpose: LocalizedStringKey
    /// The licence's own name, which isn't translated.
    var license: String, symbol: String, website: String, file: String
    var id: String { name }
  }

  /// Only what's in this app. The Mac's has others.
  private static let projects = [
    Project(
      name: "yt-dlp", purpose: "Finds and downloads video and audio", license: "Unlicense, GPLv3+", symbol: "arrow.down.circle",
      website: "https://github.com/yt-dlp/yt-dlp", file: "License-yt-dlp"),
    Project(
      name: "FFmpeg", purpose: "Merges and converts media files", license: "LGPLv3+", symbol: "film", website: "https://ffmpeg.org", file: "License-FFmpeg"),
    Project(
      name: "QuickJS-ng", purpose: "Runs the scripts some sites need", license: "MIT", symbol: "curlybraces",
      website: "https://github.com/quickjs-ng/quickjs", file: "License-QuickJS"),
    Project(
      name: "Python", purpose: "Runs yt-dlp", license: "PSF 2.0", symbol: "chevron.left.forwardslash.chevron.right", website: "https://www.python.org",
      file: "License-Python"),
    Project(
      name: "OpenSSL", purpose: "Keeps connections private", license: "Apache 2.0", symbol: "lock", website: "https://www.openssl.org", file: "License-OpenSSL"),
    Project(name: "curl", purpose: "Connects to FTP servers", license: "curl", symbol: "server.rack", website: "https://curl.se", file: "License-curl"),
    Project(
      name: "Borel", purpose: "Shapes the handwritten welcome", license: "OFL 1.1", symbol: "signature",
      website: "https://github.com/RosaWagner/Borel", file: "License-Borel"),
  ]

  var body: some View {
    Form {
      Section {
        ForEach(Self.projects) { project in
          NavigationLink {
            LicensePage(name: project.name, file: project.file, website: project.website)
          } label: {
            HStack(spacing: 12) {
              Image(systemName: project.symbol)
                .font(.title3)
                .foregroundStyle(.tint)
                .frame(width: 32, height: 40)
              VStack(alignment: .leading, spacing: 2) {
                Text(verbatim: project.name).fontWeight(.medium)
                Text(project.purpose).font(.footnote).foregroundStyle(.secondary)
                Text(verbatim: project.license).font(.caption2).foregroundStyle(.tertiary)
              }
            }
          }
        }
      } header: {
        Text("Swirl is built with these open-source projects.").textCase(nil)
      } footer: {
        Text("Thank you to everyone who contributes to them.")
      }
      .listRowBackground(Color.cardFill)
    }
    .softBottomEdge()
    .canvasForm()
  }
}

private struct LicensePage: View {
  let name: String
  let file: String
  let website: String
  @State private var lines: [String] = []

  var body: some View {
    ScrollView {
      // Some of these texts are thousands of lines long, so only the visible ones are laid out.
      LazyVStack(alignment: .leading, spacing: 0) {
        ForEach(lines.indices, id: \.self) { index in
          Text(verbatim: lines[index].isEmpty ? " " : lines[index]).font(.caption.monospaced()).frame(maxWidth: .infinity, alignment: .leading)
        }
      }
      .padding(Metrics.margin)
    }
    .softBottomEdge()
    .onCanvas()
    .pageTitle(name)
    .toolbar { if let url = URL(string: website) { ToolbarItem(placement: .topBarTrailing) { Link(destination: url) { Label("Open Website", systemImage: "safari") } } } }
    .task {
      guard let url = Bundle.main.url(forResource: file, withExtension: "txt") else { return }
      lines = ((try? String(contentsOf: url, encoding: .utf8)) ?? "").components(separatedBy: "\n")
    }
  }
}
