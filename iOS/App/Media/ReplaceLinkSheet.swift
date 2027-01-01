import DownloadKit
import SwiftUI

/// A new address for a download's file, such as one from the website once its link expired. It's only taken once it
/// shows the same file (`WebDownloadStore.replaceLink`), and then the download goes on where it stopped; otherwise the sheet
/// says why, and nothing changes.
struct ReplaceLinkSheet: View {
  @Environment(WebDownloadStore.self) private var web
  @Environment(\.dismiss) private var dismiss
  let download: WebDownload
  @State private var link = ""
  @State private var isChecking = false
  @State private var problem: String?
  @FocusState private var isFocused: Bool

  var body: some View {
    NavigationStack {
      Form {
        Section {
          TextField("New Link", text: $link, prompt: Text("The new address of the same file"))
            .keyboardType(.URL)
            .textContentType(.URL)
            .textInputAutocapitalization(.never)
            .autocorrectionDisabled()
            .submitLabel(.done)
            .focused($isFocused)
            .onSubmit(replace)
            .disabled(isChecking)
        } header: {
          if download.state == .failed, let message = download.status.message { Text(message) }
        } footer: {
          Text("Swirl only takes the new link if it has the same file: the same size, and the same version or checksum, or the same bytes as what’s already here. Then the download goes on where it stopped. A sign-in only goes along to the same site.")
        }
        .listRowBackground(Color.cardFill)
        Section("Current Link") {
          Text(download.status.url.absoluteString).font(.footnote).foregroundStyle(.secondary).textSelection(.enabled).lineLimit(4)
        }
        .listRowBackground(Color.cardFill)
        if isChecking {
          Section {
            Label {
              Text("Checking that the new link has the same file…")
            } icon: {
              ProgressView()
            }
          }
          .listRowBackground(Color.cardFill)
        }
        if let problem {
          Section { NoticeLabel(text: problem, symbol: "xmark.octagon.fill", tint: .red) }.listRowBackground(Color.cardFill)
        }
      }
      .canvasForm()
      .navigationTitle("Replace Link")
      .navigationBarTitleDisplayMode(.inline)
      .toolbar { ToolbarItem(placement: .cancellationAction) { Button("Cancel", systemImage: "xmark") { dismiss() } } }
      .safeAreaInset(edge: .bottom) {
        BigButton(title: "Replace", symbol: "link") { replace() }
          .disabled(link.allSatisfy(\.isWhitespace) || isChecking)
      }
    }
    .onAppear { isFocused = true }
  }

  private func replace() {
    let text = link
    guard !text.allSatisfy(\.isWhitespace), !isChecking else { return }
    isChecking = true
    problem = nil
    Task {
      do {
        // The person put it in the field, so it may be in the same network.
        try await web.replaceLink(text, of: download.id, typedByPerson: true)
        isChecking = false
        Haptics.play(.success)
        dismiss()
      } catch {
        problem = error.localizedDescription
        isChecking = false
        Haptics.play(.failure)
      }
    }
  }
}
