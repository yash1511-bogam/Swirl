import SwiftUI

// What the shown server's own pages are made of, the same on the Mac, iPhone and iPad. The iOS project lists this file and
// the other ServerPage files among those it shares with the Mac.

/// A section of a page about the shown server, as each app draws its sections: a card on the Mac, a section on iPhone and iPad.
struct PageSection<Content: View, Header: View, Footer: View>: View {
  private let content: Content
  private let header: Header
  private let footer: Footer

  init(@ViewBuilder content: () -> Content, @ViewBuilder header: () -> Header, @ViewBuilder footer: () -> Footer) {
    self.content = content()
    self.header = header()
    self.footer = footer()
  }

  var body: some View {
    #if os(macOS)
    CardSection { content } header: { header } footer: { footer }
    #else
    Section { content } header: { header } footer: { footer }
    #endif
  }
}

extension PageSection where Footer == EmptyView {
  init(@ViewBuilder content: () -> Content, @ViewBuilder header: () -> Header) {
    self.init(content: content, header: header, footer: { EmptyView() })
  }
}

extension PageSection where Header == EmptyView {
  init(@ViewBuilder content: () -> Content, @ViewBuilder footer: () -> Footer) {
    self.init(content: content, header: { EmptyView() }, footer: footer)
  }
}

extension PageSection where Header == EmptyView, Footer == EmptyView {
  init(@ViewBuilder content: () -> Content) {
    self.init(content: content, header: { EmptyView() }, footer: { EmptyView() })
  }
}

/// A folder on the shown server: typed, or one of those it's known to let other devices name. A device can't list the server's
/// folders, and the server checks whatever comes against the folders it allows.
struct ServerFolderField: View {
  let title: Text
  @Binding var path: String
  let known: [String]
  var prompt = "/"

  init(title: LocalizedStringKey, path: Binding<String>, known: [String], prompt: String = "/") {
    self.init(label: Text(title), path: path, known: known, prompt: prompt)
  }

  /// One named by what it stands for, such as another device's folder.
  init(verbatim: String, path: Binding<String>, known: [String], prompt: String = "/") {
    self.init(label: Text(verbatim: verbatim), path: path, known: known, prompt: prompt)
  }

  private init(label: Text, path: Binding<String>, known: [String], prompt: String) {
    title = label
    _path = path
    self.known = known
    self.prompt = prompt
  }

  var body: some View {
    LabeledContent {
      HStack(spacing: 6) {
        TextField(text: $path, prompt: Text(verbatim: prompt)) { title }
          .labelsHidden()
          .autocorrectionDisabled()
          #if os(iOS)
          .textInputAutocapitalization(.never)
          #endif
          .multilineTextAlignment(.trailing)
        if !known.isEmpty {
          Menu {
            ForEach(known, id: \.self) { folder in
              Button(folder) { path = folder }
            }
          } label: {
            Label("Folders on the Server", systemImage: "folder")
              .labelStyle(.iconOnly)
          }
          .fixedSize()
          .help(Text("Folders on the Server"))
        }
      }
    } label: {
      title
    }
  }
}

/// A sheet of the shown server's pages, as each app shows its sheets: with the buttons below on the Mac, in the navigation bar
/// on iPhone and iPad. Cancel only closes it; what it opened there is let go of by the sheet's own `onDisappear`.
struct ServerSheet<Content: View, Actions: View>: View {
  let title: String
  @ViewBuilder var content: Content
  @ViewBuilder var actions: Actions
  @Environment(\.dismiss) private var dismiss

  var body: some View {
    #if os(macOS)
    VStack(spacing: 0) {
      Text(title)
        .font(.headline)
        .padding(.top, 16)
        .accessibilityAddTraits(.isHeader)
      Form { content }
        .formStyle(.grouped)
      Divider()
      HStack {
        Spacer()
        Button("Cancel", role: .cancel) { dismiss() }
          .keyboardShortcut(.cancelAction)
        actions
      }
      .padding()
    }
    .frame(minWidth: 500, idealWidth: 540, minHeight: 480, idealHeight: 620)
    .sheetSurface()
    #else
    NavigationStack {
      Form { content }
        .navigationTitle(title)
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
          ToolbarItem(placement: .cancellationAction) { Button("Cancel", role: .cancel) { dismiss() } }
          ToolbarItemGroup(placement: .confirmationAction) { actions }
        }
    }
    #endif
  }
}

/// A finished task's outcome on the server, or what went wrong, for an alert.
struct PageNotice: Identifiable {
  let id = UUID()
  var title: String
  var message: String

  init(title: String, message: String) {
    self.title = title
    self.message = message
  }

  init(failed title: String, _ error: any Error) {
    self.title = title
    message = error.localizedDescription
  }
}

extension View {
  /// Shows a notice of the shown server's pages as an alert.
  func pageNotice(_ notice: Binding<PageNotice?>) -> some View {
    alert(notice.wrappedValue?.title ?? "", isPresented: Binding { notice.wrappedValue != nil } set: { if !$0 { notice.wrappedValue = nil } }, presenting: notice.wrappedValue) { _ in
      Button("OK") { notice.wrappedValue = nil }
    } message: { shown in
      Text(shown.message)
    }
  }
}

/// Words that the shown server's pages share.
enum ServerPageWords {
  /// Why a control is disabled: this device's rights there don't allow it.
  static var needsManage: String { String(localized: "Changing this needs the right to manage on the server.") }
}
