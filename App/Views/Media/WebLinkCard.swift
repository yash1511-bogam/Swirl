import DownloadKit
import SwiftUI

/// What the links were found to be, and what else they can be taken as.
struct LinkKindBar: View {
  let draft: LinkDraft
  let choose: @MainActor (LinkFacts.Kind) -> Void

  var body: some View {
    if let facts = draft.facts, let kind = draft.kind {
      HStack(spacing: 12) {
        Image(systemName: kind.symbol)
          .font(.title3)
          .foregroundStyle(.tint)
          .frame(width: 28)
          .accessibilityHidden(true)
        VStack(alignment: .leading, spacing: 2) {
          Text(kind.title).fontWeight(.medium)
          if let detail = detail(facts, kind) {
            Text(detail)
              .font(.callout)
              .foregroundStyle(.secondary)
              .lineLimit(1)
              .truncationMode(.middle)
              .monospacedDigit()
          }
          if !facts.isConfirmed, let problem = facts.problem?.errorDescription {
            Text("Swirl couldn’t ask the server, so it guessed from the address. \(problem)")
              .font(.callout)
              .foregroundStyle(.orange)
              .fixedSize(horizontal: false, vertical: true)
              .textSelection(.enabled)
          }
        }
        .accessibilityElement(children: .combine)
        Spacer(minLength: 8)
        if draft.choices.count > 1 {
          Picker("Download As", selection: Binding(get: { kind }, set: choose)) {
            ForEach(draft.choices, id: \.self) { choice in
              Label(choice.title, systemImage: choice.symbol).tag(choice)
            }
          }
          .pickerStyle(.menu)
          .fixedSize()
          .help("Take the links as something else")
        }
      }
      .padding(.horizontal, 16)
      .padding(.vertical, 10)
      .card(cornerRadius: 16, darkOpacity: 0.4)
    }
  }

  /// "debian.iso · 3.9 GB", the site of a page, or how many links there are.
  private func detail(_ facts: LinkFacts, _ kind: LinkFacts.Kind) -> String? {
    var parts: [String] = []
    let count = draft.batch.others.count + draft.batch.magnets.count
    if count > 1 { parts.append(String(localized: "Links: \(count)")) }
    switch kind {
    case .videoPage, .page: parts.append(facts.url.host(percentEncoded: false) ?? facts.url.absoluteString)
    case .magnet: break
    case .file, .torrent, .metalink:
      if count == 1 { parts.append(facts.name ?? LinkFacts.likelyName(of: facts.url)) }
      if count == 1, kind == .file, let size = facts.size { parts.append(Format.bytes(size)) }
    }
    return parts.isEmpty ? nil : parts.joined(separator: " · ")
  }
}

/// The choices for links that aren't video or audio: a file or many, a page's files by kind, or torrents.
struct WebLinkCard: View {
  @Bindable var draft: LinkDraft
  let handler: LinkHandler
  let choose: @MainActor (LinkFacts.Kind) -> Void
  let add: @MainActor () -> Void
  @Environment(AppSettings.self) private var settings
  /// Set while the places are a paired server's, whose folders this Mac can't browse.
  @Environment(\.serverFolders) private var serverFolders

  var body: some View {
    VStack(alignment: .leading, spacing: 18) {
      switch handler {
      case .webDownloads: files
      case .pageFiles: pageFiles
      case .torrents: torrents
      case .media: EmptyView()
      }
      if handler != .torrents { SignInFields(draft: draft) }
      if handler != .torrents { ServiceFetchToggle(draft: draft) }
      if let problem = draft.problem { ProblemLabel(text: problem) }
      footer
    }
    .padding(18)
    .card(cornerRadius: 20, darkOpacity: 0.4)
  }

  // MARK: Files

  @ViewBuilder private var files: some View {
    if draft.kind == .metalink, draft.isSingle {
      Label("Swirl downloads every file this Metalink file lists, each from its mirrors and checked with its checksums.", systemImage: "list.bullet.rectangle")
        .foregroundStyle(.secondary)
        .fixedSize(horizontal: false, vertical: true)
      Label("A file that’s also a torrent goes to your transfers, and loads from peers and its mirrors at once.", systemImage: "arrow.triangle.branch")
        .foregroundStyle(.secondary)
        .fixedSize(horizontal: false, vertical: true)
    } else if draft.isSingle {
      CardField("Name") {
        TextField("Name", text: $draft.name, prompt: Text(draft.facts?.name ?? LinkFacts.likelyName(of: draft.batch.others[0])))
          .textFieldStyle(.roundedBorder)
          .labelsHidden()
        if draft.facts?.canContinue == false {
          Label(DownloadWarning.cannotContinue.message, systemImage: "exclamationmark.triangle.fill")
            .font(.callout)
            .foregroundStyle(.orange)
            .fixedSize(horizontal: false, vertical: true)
        }
      }
      CardField("Mirrors") {
        TextField("Mirrors", text: $draft.mirrors, prompt: Text("Other addresses of the same file, one per line"), axis: .vertical)
          .textFieldStyle(.roundedBorder)
          .lineLimit(1...4)
          .labelsHidden()
      }
      CardField("Checksum") {
        TextField("Checksum", text: $draft.checksum, prompt: Text("SHA-256 or SHA-512, as the website shows it"))
          .textFieldStyle(.roundedBorder)
          .font(.body.monospaced())
          .labelsHidden()
        ChecksumNote(draft: draft)
      }
    } else {
      LinksPreview(preview: draft.preview, count: draft.batch.others.count)
    }
  }

  // MARK: A page's files

  @ViewBuilder private var pageFiles: some View {
    if draft.isReadingPage {
      HStack(spacing: 8) {
        ProgressView().controlSize(.small)
        Text("Reading the page…").foregroundStyle(.secondary)
      }
    } else if let problem = draft.pageProblem {
      ProblemLabel(text: problem, isWarning: true)
      Button("Look for Video or Audio") { choose(.videoPage) }
    } else if let page = draft.page {
      PageKindChips(page: page, selection: $draft.pageKinds)
      if !draft.pageFiles.isEmpty {
        LinksPreview(preview: Self.preview(draft.pageFiles.map(\.name)), count: draft.pageFiles.count)
      }
    }
  }

  static func preview(_ names: [String]) -> LinkDraft.Preview {
    guard names.count > 5 else { return LinkDraft.Preview(names: names, hidden: 0, last: nil) }
    return LinkDraft.Preview(names: Array(names.prefix(3)), hidden: names.count - 4, last: names.last)
  }

  // MARK: Torrents

  private var torrents: some View {
    VStack(alignment: .leading, spacing: 8) {
      Text("They’re added to Transfers like any torrent you open.")
        .foregroundStyle(.secondary)
        .fixedSize(horizontal: false, vertical: true)
      if draft.batch.others.count > 1 { LinksPreview(preview: draft.preview, count: draft.batch.others.count) }
    }
  }

  // MARK: Adding

  private var footer: some View {
    HStack(spacing: 10) {
      if handler != .torrents {
        LocationButton(
          location: Binding(get: { draft.location ?? settings.downloadLocation }, set: { draft.location = $0 }),
          asksLater: serverFolders == nil && settings.asksWhereToSave && draft.location == nil && settings.downloadCloud == nil && draft.category == nil)
        WebCategoryMenu(category: $draft.category)
      }
      Spacer(minLength: 12)
      if let size = draft.size {
        Text(Format.bytes(size)).font(.callout).foregroundStyle(.secondary).monospacedDigit()
      } else if handler == .pageFiles, !draft.pageFiles.isEmpty {
        Text("Files: \(draft.pageFiles.count)").font(.callout).foregroundStyle(.secondary).monospacedDigit()
      }
      Button(action: add) {
        Label(title, systemImage: handler == .torrents ? "plus" : "arrow.down")
          .padding(.horizontal, 6)
      }
      .buttonStyle(.borderedProminent)
      .buttonBorderShape(.capsule)
      .controlSize(.large)
      .disabled(!draft.canAdd)
    }
  }

  private var title: LocalizedStringKey {
    switch handler {
    case .torrents: "Add Torrent"
    case .webDownloads: draft.isSingle && draft.kind == .file ? "Download File" : "Download All"
    default: "Download"
    }
  }
}

/// A titled part of a card, like the format and quality of a video.
struct CardField<Content: View>: View {
  let title: LocalizedStringKey
  @ViewBuilder var content: Content

  init(_ title: LocalizedStringKey, @ViewBuilder content: () -> Content) {
    self.title = title
    self.content = content()
  }

  var body: some View {
    VStack(alignment: .leading, spacing: 8) {
      Text(title)
        .font(.subheadline.weight(.medium))
        .foregroundStyle(.secondary)
        .accessibilityAddTraits(.isHeader)
      content
    }
  }
}

/// Whether a typed checksum can be read, and what kind it is.
private struct ChecksumNote: View {
  let draft: LinkDraft

  var body: some View {
    if let digest = draft.digest {
      if digest.algorithm.isWeak {
        Label(DownloadWarning.weakCheck(digest.algorithm).message, systemImage: "exclamationmark.triangle.fill").foregroundStyle(.orange)
      } else {
        Label(digest.algorithm.label, systemImage: "checkmark.seal").foregroundStyle(.secondary)
      }
    } else if !draft.isChecksumReadable {
      Label(WebDownloadProblem.unreadableChecksum.errorDescription ?? "", systemImage: "exclamationmark.triangle.fill").foregroundStyle(.orange)
    }
  }
}

/// A list of links or a numbered series written out: the first few names, how many are between, and the last.
struct LinksPreview: View {
  let preview: LinkDraft.Preview
  let count: Int

  var body: some View {
    VStack(alignment: .leading, spacing: 3) {
      Text("Files: \(count)")
        .font(.subheadline.weight(.medium))
        .foregroundStyle(.secondary)
        .accessibilityAddTraits(.isHeader)
      ForEach(Array(preview.names.enumerated()), id: \.offset) { _, name in line(name) }
      if preview.hidden > 0 {
        Text("and \(preview.hidden) more").font(.callout).foregroundStyle(.secondary).monospacedDigit()
      }
      if let last = preview.last { line(last) }
    }
    .accessibilityElement(children: .combine)
  }

  private func line(_ name: String) -> some View {
    Text(name)
      .font(.callout.monospaced())
      .lineLimit(1)
      .truncationMode(.middle)
  }
}

/// The kinds of files a page links to, each with how many there are, to choose which to download.
struct PageKindChips: View {
  let page: PageLinks
  @Binding var selection: Set<ContentKind>

  var body: some View {
    VStack(alignment: .leading, spacing: 8) {
      HStack {
        Text("Choose What to Download")
          .font(.subheadline.weight(.medium))
          .foregroundStyle(.secondary)
          .accessibilityAddTraits(.isHeader)
        Spacer()
        Button(selection.count == page.kinds.count ? "Deselect All" : "Select All") {
          selection = selection.count == page.kinds.count ? [] : Set(page.kinds)
        }
        .buttonStyle(.borderless)
        .font(.callout)
      }
      FlowLayout(spacing: 7) {
        ForEach(page.kinds, id: \.self) { kind in
          let isOn = selection.contains(kind)
          let count = page.links.count { $0.kind == kind }
          Button {
            if isOn { selection.remove(kind) } else { selection.insert(kind) }
          } label: {
            Label {
              HStack(alignment: .firstTextBaseline, spacing: 0) {
                Text(kind.title)
                Text(verbatim: "  " + count.formatted()).foregroundStyle(isOn ? Color.white.opacity(0.8) : Color.secondary)
              }
            } icon: {
              Image(systemName: isOn ? "checkmark" : kind.symbol)
            }
            .font(.callout.weight(isOn ? .semibold : .regular))
            .monospacedDigit()
            .padding(.horizontal, 12)
            .padding(.vertical, 6)
            .foregroundStyle(isOn ? AnyShapeStyle(.white) : AnyShapeStyle(.primary))
            .background(isOn ? AnyShapeStyle(.tint) : AnyShapeStyle(.quaternary.opacity(0.7)), in: .capsule)
            .contentShape(.capsule)
          }
          .buttonStyle(.plain)
          .accessibilityLabel(Text(kind.title))
          .accessibilityValue(Text("Files: \(count)"))
          .accessibilityAddTraits(isOn ? .isSelected : [])
        }
      }
    }
  }
}

/// A name and password, or cookies and headers the person copied from their browser, for the site the links are on.
struct SignInFields: View {
  @Bindable var draft: LinkDraft
  @State private var isOpen = false

  var body: some View {
    DisclosureGroup(isExpanded: $isOpen) {
      VStack(alignment: .leading, spacing: 10) {
        HStack(spacing: 10) {
          TextField("User Name", text: $draft.user).textContentType(.username)
          SecureField("Password", text: $draft.password).textContentType(.password)
        }
        TextField("Cookies", text: $draft.cookies, prompt: Text("Cookies, as your browser sends them"), axis: .vertical)
          .lineLimit(1...3)
        TextField("Headers", text: $draft.headers, prompt: Text("Headers, one per line: “Name: value”"), axis: .vertical)
          .lineLimit(1...4)
          .font(.body.monospaced())
        if DownloadSignIn.unreadableHeaders(draft.headers) > 0 {
          Label("Lines without “Name: value” are left out.", systemImage: "exclamationmark.triangle.fill").font(.callout).foregroundStyle(.orange)
        }
        Label(note, systemImage: "lock")
          .font(.callout)
          .foregroundStyle(.secondary)
          .fixedSize(horizontal: false, vertical: true)
      }
      .textFieldStyle(.roundedBorder)
      .padding(.top, 8)
    } label: {
      Label("Sign In", systemImage: "person.badge.key")
        .font(.subheadline.weight(.medium))
        .foregroundStyle(.secondary)
    }
    .onAppear { if draft.facts?.problem?.wantsSignIn == true { isOpen = true } }
  }

  private var note: String {
    let host = draft.signInHost ?? ""
    return String(localized: "Kept only in Swirl’s encrypted store, and sent only to \(host).")
  }
}

/// The category for new web downloads, or what its rules say: the server's while one is shown.
struct WebCategoryMenu: View {
  @Environment(TorrentStore.self) private var store
  @Binding var category: String?

  var body: some View {
    let categories = store.shownCategories
    if !categories.categories.isEmpty {
      Menu {
        Picker("Category", selection: $category) {
          Text("Automatic").tag(String?.none)
          Divider()
          ForEach(categories.categories) { category in
            Text(category.name).tag(Optional(category.id))
          }
        }
        .pickerStyle(.inline)
      } label: {
        if let chosen = categories.category(category) {
          Label { Text(chosen.name) } icon: { CategoryDot(colour: chosen.colour) }
        } else {
          Label("Automatic", systemImage: "tag")
        }
      }
      .menuIndicator(.hidden)
      .buttonStyle(.bordered)
      .buttonBorderShape(.capsule)
      .controlSize(.large)
      .fixedSize()
      .accessibilityLabel("Category")
      .help("Category")
    }
  }
}

/// In a sheet for magnet links: links to the web go to Downloads instead, which finds out what they are.
struct WebLinksNotice: View {
  @Environment(TorrentStore.self) private var store
  let text: String
  let dismiss: @MainActor () -> Void

  static func applies(to text: String) -> Bool { !LinkBatch(text: text, limit: 1_000).others.isEmpty }

  var body: some View {
    HStack(alignment: .firstTextBaseline) {
      Label("These are links to the web. Downloads finds out what they are: files, pages, torrents, video or audio.", systemImage: "arrow.down.circle")
        .foregroundStyle(.secondary)
        .fixedSize(horizontal: false, vertical: true)
      Spacer()
      Button("Open in Downloads") {
        store.downloadLinks(text)
        dismiss()
      }
    }
  }
}
