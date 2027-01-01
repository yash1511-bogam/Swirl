import SwiftUI
import UIKit

/// Settings › Advanced and Help: the diagnostics report that people make and share themselves when they ask for help.
/// It opens as a sheet of its own, so that it works from a page in a sheet too.
struct DiagnosticsSection: View {
  @Environment(TorrentStore.self) private var store: TorrentStore?
  @State private var isShowing = false

  var body: some View {
    if let store {
      Section {
        Button { isShowing = true } label: {
          Label("Diagnostics Report", systemImage: "doc.text.magnifyingglass")
        }
        .sheet(isPresented: $isShowing) {
          NavigationStack { DiagnosticsPage(ofServer: store.remote != nil) }
            .environment(store)
        }
      } footer: {
        // While a server is shown, it's the server's own report, which it makes about itself.
        if let remote = store.remote {
          Text("The report is about “\(remote.name)”, which makes it itself. Addresses and paths are left out.")
        } else {
          Text("What Swirl is doing, for someone who helps you. You see all of it before you share it. It has no names, addresses or links, and Swirl never sends it by itself.")
        }
      }
      .listRowBackground(Color.cardFill)
    }
  }
}

/// The whole report, which can be read, selected, copied and shared, and nothing else happens with it.
struct DiagnosticsPage: View {
  @Environment(TorrentStore.self) private var store
  @Environment(\.dismiss) private var dismiss
  /// Whether it's the shown server's report rather than this device's (ServerMirror+Pages.swift).
  var ofServer = false
  @State private var report: String?
  @State private var problem: String?

  var body: some View {
    ScrollView {
      VStack(alignment: .leading, spacing: 16) {
        Text(
          ofServer
            ? "The server made this report about itself, without addresses and paths. Read it before you share it. It’s in English, so that anyone who helps you can read it."
            : "Swirl made this report on this device. Read it before you share it. It’s in English, so that anyone who helps you can read it."
        )
          .font(.subheadline)
          .foregroundStyle(.secondary)
        if let problem {
          ProblemLabel(text: problem)
        } else if let report {
          Text(report)
            .font(.system(.footnote, design: .monospaced))
            .textSelection(.enabled)
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(12)
            .background(Color.cardFill, in: .rect(cornerRadius: 12))
        } else {
          ProgressView("Making the report…")
            .frame(maxWidth: .infinity)
            .padding(.top, 40)
        }
      }
      .padding()
    }
    .navigationTitle("Diagnostics Report")
    .navigationBarTitleDisplayMode(.inline)
    .toolbar {
      ToolbarItem(placement: .cancellationAction) { Button("Done", systemImage: "checkmark") { dismiss() } }
      if let report {
        ToolbarItem(placement: .primaryAction) {
          ShareLink(item: report, subject: Text("Swirl diagnostics report")) { Label("Share…", systemImage: "square.and.arrow.up") }
        }
        ToolbarItem(placement: .secondaryAction) {
          Button("Copy", systemImage: "doc.on.doc") { UIPasteboard.general.string = report }
        }
      }
    }
    .task {
      guard ofServer, let pages = store.shownPages else {
        report = await AppDiagnostics.report(store: store, about: AppDiagnostics.about())
        return
      }
      do { report = try await pages.diagnosticsReport() } catch { problem = error.localizedDescription }
    }
  }
}
