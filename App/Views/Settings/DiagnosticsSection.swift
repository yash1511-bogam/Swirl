import AppKit
import SwiftUI

/// Settings › Advanced: the diagnostics report that people make and share themselves when they ask for help.
struct DiagnosticsSection: View {
  @Environment(TorrentStore.self) private var store
  @State private var isShowing = false

  var body: some View {
    CardSection {
      // While a server is shown, it's the server's own report, which it makes about itself.
      if let remote = store.remote { ServerOnlyNote(text: String(localized: "The report is about “\(remote.name)”, which makes it itself. Addresses and paths are left out.")) }
      LabeledContent {
        Button("Make Report…") { isShowing = true }
      } label: {
        Text("Diagnostics Report")
        Text("What Swirl is doing, for someone who helps you. You see all of it before you share it.")
      }
    } footer: {
      Text("It has no names, addresses or links. Swirl never sends it by itself.")
    }
    .appSheet(isPresented: $isShowing) { DiagnosticsReportSheet(ofServer: store.remote != nil) }
  }
}

/// Help: the same report, for a window that may not know the transfers.
struct DiagnosticsHelpSection: View {
  @Environment(TorrentStore.self) private var store: TorrentStore?
  @State private var isShowing = false

  var body: some View {
    CardSection("Getting Help") {
      VStack(alignment: .leading, spacing: 2) {
        Text("Diagnostics report")
        Text("Make one here or in Settings › Advanced. It says what Swirl is doing without names, addresses or links, and you see all of it before you share it.")
          .font(.callout)
          .foregroundStyle(.secondary)
      }
      .accessibilityElement(children: .combine)
      if let store {
        Button("Make Report…") { isShowing = true }
          .appSheet(isPresented: $isShowing) { DiagnosticsReportSheet().environment(store) }
      }
    }
  }
}

/// The whole report, which can be read, selected, copied and shared, and nothing else happens with it.
struct DiagnosticsReportSheet: View {
  @Environment(TorrentStore.self) private var store
  @Environment(\.dismiss) private var dismiss
  /// Whether it's the shown server's report rather than this Mac's (ServerMirror+Pages.swift).
  var ofServer = false
  @State private var report: String?
  @State private var problem: String?

  var body: some View {
    VStack(alignment: .leading, spacing: 12) {
      Text("Diagnostics Report")
        .font(.title2.bold())
        .accessibilityAddTraits(.isHeader)
      Text(
        ofServer
          ? "The server made this report about itself, without addresses and paths. Read it before you share it. It’s in English, so that anyone who helps you can read it."
          : "Swirl made this report on this device. Read it before you share it. It’s in English, so that anyone who helps you can read it."
      )
        .foregroundStyle(.secondary)
        .fixedSize(horizontal: false, vertical: true)
      Group {
        if let problem {
          ProblemLabel(text: problem)
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        } else if let report {
          ScrollView {
            Text(report)
              .font(.system(.callout, design: .monospaced))
              .textSelection(.enabled)
              .frame(maxWidth: .infinity, alignment: .leading)
              .padding(10)
          }
          .background(.background.secondary, in: .rect(cornerRadius: 8))
        } else {
          ProgressView("Making the report…")
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
      }
      .frame(minHeight: 280)
      HStack {
        Button("Copy") {
          NSPasteboard.general.clearContents()
          NSPasteboard.general.setString(report ?? "", forType: .string)
        }
        .disabled(report == nil)
        if let report {
          ShareLink(item: report, subject: Text("Swirl diagnostics report")) { Label("Share…", systemImage: "square.and.arrow.up") }
        }
        Spacer()
        Button("Done") { dismiss() }
          .keyboardShortcut(.defaultAction)
      }
    }
    .padding(20)
    .frame(minWidth: 520, idealWidth: 600, minHeight: 460, idealHeight: 560)
    .task {
      guard ofServer, let pages = store.shownPages else {
        report = await AppDiagnostics.report(store: store, about: AppDiagnostics.about())
        return
      }
      do { report = try await pages.diagnosticsReport() } catch { problem = error.localizedDescription }
    }
  }
}
