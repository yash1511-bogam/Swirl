import DownloadKit
import SwiftUI

/// Everything about one web download: its connections with their speeds, the mirrors and how each does, the check, what
/// the server said proves the file is the same, its sign-in, and where it goes.
struct WebDownloadDetails: View {
  @Environment(WebDownloadStore.self) private var web
  @Environment(TorrentStore.self) private var store
  @Environment(CloudStore.self) private var cloud
  @Environment(\.dismiss) private var dismiss
  let id: String
  @State private var mirror = ""
  @State private var checksum = ""
  @State private var problem: String?
  @State private var isSigningIn = false

  var body: some View {
    NavigationStack {
      Group {
        if let download = web.download(id) {
          form(download)
        } else {
          ContentUnavailableView("No Downloads", systemImage: "arrow.down.circle")
        }
      }
      .sheetTitle("Details")
      .toolbar {
        ToolbarItem(placement: .confirmationAction) { Button("Done") { dismiss() } }
      }
    }
    .frame(width: 540, height: 600)
  }

  private func form(_ download: WebDownload) -> some View {
    let status = download.status
    return Form {
      Section {
        LabeledContent("Name") { Text(status.name).textSelection(.enabled).multilineTextAlignment(.trailing) }
        LabeledContent("Address") { Text(status.url.absoluteString).textSelection(.enabled).lineLimit(3).truncationMode(.middle) }
        LabeledContent("Status") { Text(WebDownloadStatus.describe(download)).monospacedDigit().multilineTextAlignment(.trailing) }
        if let reason = download.reason { Text(reason).foregroundStyle(.secondary) }
      }

      Section("Connections") {
        if status.connections.isEmpty {
          Text("No connections are open right now.").foregroundStyle(.secondary)
        }
        ForEach(status.connections) { connection in
          LabeledContent {
            Text(Format.rate(connection.speed)).monospacedDigit()
          } label: {
            Text([connection.host, WebDownloadStatus.transport(connection.transport)].compactMap(\.self).joined(separator: " · "))
            Text(WebDownloadStatus.part(connection)).monospacedDigit()
          }
        }
      }

      // Its own speed limit: WebDownloadLimitSection.swift.
      WebDownloadLimitSection(download: download)

      Section {
        ForEach(Array(status.sources.enumerated()), id: \.offset) { _, source in
          LabeledContent {
            Text(WebDownloadStatus.state(source))
          } label: {
            Text(source.host)
            Text(sourceLine(source)).monospacedDigit()
            if let problem = source.problem?.errorDescription { Text(problem).foregroundStyle(.orange) }
          }
        }
        HStack {
          TextField("Add Mirror", text: $mirror, prompt: Text("Another address of the same file"))
            .labelsHidden()
            .onSubmit(addMirror)
          Button("Add", action: addMirror).disabled(mirror.allSatisfy(\.isWhitespace))
        }
      } header: {
        Text("Mirrors")
      } footer: {
        Text("A mirror never gets this download’s sign-in.").foregroundStyle(.secondary)
      }

      Section("Check") {
        if status.state == .checking {
          LabeledContent("Checking…") { Text(status.checked.map { Format.percent($0) } ?? "").monospacedDigit() }
        } else if let message = download.checkMessage {
          Label(message, systemImage: status.check.result == .matched ? "checkmark.seal.fill" : "questionmark.diamond")
        } else {
          Text("It’s checked once it’s complete.").foregroundStyle(.secondary)
        }
        ForEach(download.warningMessages, id: \.self) { warning in
          Label(warning, systemImage: "exclamationmark.triangle.fill").foregroundStyle(.orange)
        }
        HStack {
          TextField("Checksum", text: $checksum, prompt: Text("SHA-256 or SHA-512, as the website shows it"))
            .labelsHidden()
            .font(.body.monospaced())
            .onSubmit(addChecksum)
          Button("Add", action: addChecksum).disabled(checksum.allSatisfy(\.isWhitespace))
        }
      }

      Section("Server") {
        if let type = status.type { LabeledContent("Type") { Text(type).textSelection(.enabled) } }
        Text(WebDownloadStatus.continuing(status)).foregroundStyle(.secondary)
        ForEach(Array(status.sources.enumerated()), id: \.offset) { _, source in
          if let validator = source.validator {
            if let etag = validator.etag {
              LabeledContent {
                Text(etag).textSelection(.enabled).font(.callout.monospaced()).lineLimit(1).truncationMode(.middle)
              } label: {
                Text(verbatim: "ETag")
                Text(source.host)
              }
            }
            if let modified = validator.lastModified {
              LabeledContent {
                Text(modified.formatted(date: .abbreviated, time: .standard))
              } label: {
                Text("Last Modified")
                Text(source.host)
              }
            }
          }
        }
      }

      Section("Sign In") {
        Text(download.note.hasSignIn ? "Saved for this download in Swirl’s encrypted store." : "None").foregroundStyle(.secondary)
        Button(download.note.hasSignIn ? "Change…" : "Sign In…") { isSigningIn = true }
      }

      Section {
        LabeledContent("Saved To") { place(download) }
        LabeledContent("Category") { CategoryCell(id: download.note.category) }
        LabeledContent("Added") { Text(status.added.formatted(date: .abbreviated, time: .shortened)) }
        if let finished = status.finished {
          LabeledContent("Completed") { Text(finished.formatted(date: .abbreviated, time: .shortened)) }
        }
        ForEach(download.note.results, id: \.self) { Label($0, systemImage: "checkmark.circle") }
        ForEach(download.note.problems, id: \.self) { Label($0, systemImage: "exclamationmark.triangle.fill").foregroundStyle(.orange) }
      }

      if let problem {
        Section { ProblemLabel(text: problem) }
      }
    }
    .formStyle(.grouped)
    .appSheet(isPresented: $isSigningIn) { WebSignInSheet(download: download) }
  }

  /// "Connections: 2 · 1.2 GB · Errors: 1".
  private func sourceLine(_ source: DownloadSourceStatus) -> String {
    var parts = [String(localized: "Connections: \(source.connections)")]
    if source.speed >= 1 { parts.append(Format.rate(source.speed)) }
    if source.received > 0 { parts.append(Format.bytes(source.received)) }
    if source.errors > 0 { parts.append(String(localized: "Errors: \(source.errors)")) }
    return parts.joined(separator: " · ")
  }

  @ViewBuilder private func place(_ download: WebDownload) -> some View {
    if let location = download.cloudLocation {
      Text(cloud.title(of: location)).multilineTextAlignment(.trailing)
    } else if let file = download.status.file ?? download.status.destination.folder {
      Text(file.path).textSelection(.enabled).lineLimit(2).truncationMode(.middle)
    }
  }

  private func addMirror() {
    let text = mirror
    guard !text.allSatisfy(\.isWhitespace) else { return }
    Task {
      do {
        try await web.addMirror(text, to: id)
        mirror = ""
        problem = nil
      } catch {
        problem = error.localizedDescription
      }
    }
  }

  private func addChecksum() {
    let text = checksum
    guard !text.allSatisfy(\.isWhitespace) else { return }
    Task {
      do {
        try await web.addChecksum(text, to: id)
        checksum = ""
        problem = nil
      } catch {
        problem = error.localizedDescription
      }
    }
  }
}
