import DownloadKit
import SwiftUI

/// What the links were found to be, and what else they can be taken as.
struct LinkKindRow: View {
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
          Text(kind.title).font(.subheadline.weight(.semibold))
          if let detail = LinkKindRow.detail(draft, facts, kind) {
            Text(detail.keepingUnits).font(.caption).foregroundStyle(.secondary).lineLimit(2).truncationMode(.middle).monospacedDigit()
          }
          if !facts.isConfirmed, let problem = facts.problem?.errorDescription {
            Text("Swirl couldn’t ask the server, so it guessed from the address. \(problem)").font(.caption).foregroundStyle(.orange)
          }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .accessibilityElement(children: .combine)
        if draft.choices.count > 1 {
          Menu {
            Picker("Download As", selection: Binding(get: { kind }, set: choose)) {
              ForEach(draft.choices, id: \.self) { Label($0.title, systemImage: $0.symbol).tag($0) }
            }
          } label: {
            Label("Download As", systemImage: "arrow.triangle.swap")
              .labelStyle(.iconOnly)
              .font(.body.weight(.semibold))
              .frame(width: 34, height: 34)
              .background(.tint.opacity(0.14), in: .circle)
              .frame(width: Metrics.touch, height: Metrics.touch)
              .contentShape(.rect)
          }
          .accessibilityValue(kind.title)
        }
      }
      .padding(.leading, 16)
      .padding(.trailing, 8)
      .padding(.vertical, 8)
      .frame(minHeight: 60)
      .card(radius: 22)
    }
  }

  /// "debian.iso · 3.9 GB", the site of a page, or how many links there are.
  static func detail(_ draft: LinkDraft, _ facts: LinkFacts, _ kind: LinkFacts.Kind) -> String? {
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

/// The choices for links that aren't video or audio: a file or many, a page's files by kind, or torrents. The button that adds
/// them is in the bar at the bottom (`WebDownloadButton`).
struct WebLinkCard: View {
  @Bindable var draft: LinkDraft
  let handler: LinkHandler
  let choose: @MainActor (LinkFacts.Kind) -> Void
  @Environment(AppSettings.self) private var settings
  @Environment(TorrentStore.self) private var store

  var body: some View {
    VStack(alignment: .leading, spacing: 16) {
      switch handler {
      case .webDownloads: files
      case .pageFiles: pageFiles
      case .torrents:
        Text("They’re added to Transfers like any torrent you open.").font(.subheadline).foregroundStyle(.secondary)
        if draft.batch.others.count > 1 { LinksPreview(preview: draft.preview, count: draft.batch.others.count) }
      case .media: EmptyView()
      }
      if handler != .torrents {
        SignInFields(draft: draft)
        Divider()
        DestinationRow(location: Binding(get: { draft.location ?? settings.downloadLocation }, set: { draft.location = $0 }))
        ServiceFetchToggle(draft: draft)
        if !store.shownCategories.categories.isEmpty { WebCategoryRow(category: $draft.category) }
      }
      if let problem = draft.problem { NoticeLabel(text: problem, symbol: "xmark.octagon.fill", tint: .red) }
    }
    .padding(16)
    .card()
  }

  @ViewBuilder private var files: some View {
    if draft.kind == .metalink, draft.isSingle {
      Label("Swirl downloads every file this Metalink file lists, each from its mirrors and checked with its checksums.", systemImage: "list.bullet.rectangle")
        .font(.subheadline)
        .foregroundStyle(.secondary)
      Label("A file that’s also a torrent goes to your transfers, and loads from peers and its mirrors at once.", systemImage: "arrow.triangle.branch")
        .font(.subheadline)
        .foregroundStyle(.secondary)
    } else if draft.isSingle {
      CardField("Name") {
        TextField("Name", text: $draft.name, prompt: Text(draft.facts?.name ?? LinkFacts.likelyName(of: draft.batch.others[0])))
          .textInputAutocapitalization(.never)
          .autocorrectionDisabled()
          .fieldWell()
        if draft.facts?.canContinue == false { NoticeLabel(text: DownloadWarning.cannotContinue.message) }
      }
      CardField("Mirrors") {
        TextField("Mirrors", text: $draft.mirrors, prompt: Text("Other addresses of the same file, one per line"), axis: .vertical)
          .lineLimit(1...4)
          .keyboardType(.URL)
          .textInputAutocapitalization(.never)
          .autocorrectionDisabled()
          .fieldWell()
      }
      CardField("Checksum") {
        TextField("Checksum", text: $draft.checksum, prompt: Text("SHA-256 or SHA-512, as the website shows it"), axis: .vertical)
          .lineLimit(1...3)
          .font(.callout.monospaced())
          .textInputAutocapitalization(.never)
          .autocorrectionDisabled()
          .fieldWell()
        if let digest = draft.digest {
          if digest.algorithm.isWeak {
            NoticeLabel(text: DownloadWarning.weakCheck(digest.algorithm).message)
          } else {
            NoticeLabel(text: digest.algorithm.label, symbol: "checkmark.seal", tint: .secondary)
          }
        } else if !draft.isChecksumReadable {
          NoticeLabel(text: WebDownloadProblem.unreadableChecksum.errorDescription ?? "")
        }
      }
    } else {
      LinksPreview(preview: draft.preview, count: draft.batch.others.count)
    }
  }

  @ViewBuilder private var pageFiles: some View {
    if draft.isReadingPage {
      HStack(spacing: 8) {
        ProgressView()
        Text("Reading the page…").font(.subheadline).foregroundStyle(.secondary)
      }
    } else if let problem = draft.pageProblem {
      NoticeLabel(text: problem)
      Button("Look for Video or Audio") { choose(.videoPage) }
        .font(.subheadline.weight(.semibold))
        .fingerSized()
    } else if let page = draft.page {
      PageKindChips(page: page, selection: $draft.pageKinds)
      if !draft.pageFiles.isEmpty { LinksPreview(preview: LinksPreview.shorten(draft.pageFiles.map(\.name)), count: draft.pageFiles.count) }
    }
  }
}

/// Adds what the card chose, at the bottom where the thumb is.
struct WebDownloadButton: View {
  let lookup: LinkLookup
  let handler: LinkHandler
  @Environment(TorrentStore.self) private var store
  @Environment(AppSettings.self) private var settings

  var body: some View {
    let draft = lookup.draft
    Button(action: add) {
      VStack(spacing: 0) {
        Label(title, systemImage: handler == .torrents ? "plus" : "arrow.down").font(.headline)
        if let detail { Text(detail).font(.caption).monospacedDigit().opacity(0.85) }
      }
      .foregroundStyle(.white)
      .barText()
      .frame(maxWidth: .infinity, minHeight: Metrics.row, maxHeight: Metrics.row)
      .contentShape(.capsule)
    }
    .buttonStyle(.plain)
    .glassEffect(.regular.tint(.accentColor).interactive(), in: .capsule)
    .disabled(!draft.canAdd)
    .opacity(draft.canAdd ? 1 : 0.5)
  }

  private var title: LocalizedStringKey {
    switch handler {
    case .torrents: "Add Torrent"
    case .webDownloads: lookup.draft.isSingle && lookup.draft.kind == .file ? "Download File" : "Download All"
    default: "Download"
    }
  }

  private var detail: String? {
    let draft = lookup.draft
    if let size = draft.size { return Format.bytes(size) }
    if handler == .pageFiles, !draft.pageFiles.isEmpty { return String(localized: "Files: \(draft.pageFiles.count)") }
    if handler == .webDownloads, !draft.isSingle { return String(localized: "Files: \(draft.batch.others.count)") }
    return nil
  }

  private func add() {
    let draft = lookup.draft
    let location = draft.location ?? settings.downloadLocation
    // Asked where to save only where the person wants that, and no category of their choice decides it. A server's folders
    // can't be picked in the Files app, so its own place or the one chosen on the card is taken.
    if handler != .torrents, store.remote == nil, draft.category == nil, settings.asks(for: location) {
      lookup.isAsking = true
      return
    }
    Task {
      if await lookup.addFiles(to: location == settings.downloadLocation ? nil : location, store: store) {
        Haptics.play(.success)
      } else {
        Haptics.play(.failure)
      }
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
      Text(title).font(.subheadline.weight(.medium)).foregroundStyle(.secondary).accessibilityAddTraits(.isHeader)
      content
    }
  }
}

extension View {
  /// A field inside a card, on the same well as the chips.
  func fieldWell() -> some View {
    padding(.horizontal, 12)
      .padding(.vertical, 8)
      .frame(minHeight: Metrics.touch)
      .background(Color.well, in: .rect(cornerRadius: 12, style: .continuous))
  }
}

/// A list of links or a numbered series written out: the first few names, how many are between, and the last.
struct LinksPreview: View {
  let preview: LinkDraft.Preview
  let count: Int

  static func shorten(_ names: [String]) -> LinkDraft.Preview {
    guard names.count > 5 else { return LinkDraft.Preview(names: names, hidden: 0, last: nil) }
    return LinkDraft.Preview(names: Array(names.prefix(3)), hidden: names.count - 4, last: names.last)
  }

  var body: some View {
    VStack(alignment: .leading, spacing: 4) {
      Text("Files: \(count)").font(.subheadline.weight(.medium)).foregroundStyle(.secondary).accessibilityAddTraits(.isHeader)
      ForEach(Array(preview.names.enumerated()), id: \.offset) { _, name in line(name) }
      if preview.hidden > 0 { Text("and \(preview.hidden) more").font(.caption).foregroundStyle(.secondary).monospacedDigit() }
      if let last = preview.last { line(last) }
    }
    .accessibilityElement(children: .combine)
  }

  private func line(_ name: String) -> some View {
    Text(name).font(.footnote.monospaced()).lineLimit(1).truncationMode(.middle)
  }
}

/// The kinds of files a page links to, each with how many there are, to choose which to download.
struct PageKindChips: View {
  let page: PageLinks
  @Binding var selection: Set<ContentKind>

  var body: some View {
    VStack(alignment: .leading, spacing: 8) {
      HStack {
        Text("Choose What to Download").font(.subheadline.weight(.medium)).foregroundStyle(.secondary).accessibilityAddTraits(.isHeader)
        Spacer()
        Button(selection.count == page.kinds.count ? "Deselect All" : "Select All") {
          Haptics.play(.tick)
          selection = selection.count == page.kinds.count ? [] : Set(page.kinds)
        }
        .font(.subheadline)
        .fingerSized()
      }
      FlowLayout(spacing: 8) {
        ForEach(page.kinds, id: \.self) { kind in
          let isOn = selection.contains(kind)
          let count = page.links.count { $0.kind == kind }
          Button {
            Haptics.play(.tick)
            withAnimation(Motion.considerate(Motion.light)) { if isOn { selection.remove(kind) } else { selection.insert(kind) } }
          } label: {
            HStack(spacing: 6) {
              Image(systemName: isOn ? "checkmark" : kind.symbol).font(.footnote.weight(.semibold))
              Text(kind.title)
              Text(count.formatted()).foregroundStyle(isOn ? Color.white.opacity(0.8) : Color.secondary)
            }
            .font(.subheadline.weight(isOn ? .semibold : .regular))
            .monospacedDigit()
            .padding(.horizontal, 16)
            .frame(minHeight: 36)
            .foregroundStyle(isOn ? AnyShapeStyle(.white) : AnyShapeStyle(.primary))
            .background(isOn ? AnyShapeStyle(Color.accentColor.gradient) : AnyShapeStyle(Color.well), in: .capsule)
            .padding(.vertical, 4)
            .contentShape(.rect)
          }
          .buttonStyle(PressStyle(scale: 0.93))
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
      VStack(alignment: .leading, spacing: 8) {
        TextField("User Name", text: $draft.user).textContentType(.username).textInputAutocapitalization(.never).autocorrectionDisabled().fieldWell()
        SecureField("Password", text: $draft.password).textContentType(.password).fieldWell()
        TextField("Cookies", text: $draft.cookies, prompt: Text("Cookies, as your browser sends them"), axis: .vertical)
          .lineLimit(1...3)
          .textInputAutocapitalization(.never)
          .autocorrectionDisabled()
          .fieldWell()
        TextField("Headers", text: $draft.headers, prompt: Text("Headers, one per line: “Name: value”"), axis: .vertical)
          .lineLimit(1...4)
          .font(.callout.monospaced())
          .textInputAutocapitalization(.never)
          .autocorrectionDisabled()
          .fieldWell()
        if DownloadSignIn.unreadableHeaders(draft.headers) > 0 { NoticeLabel(text: String(localized: "Lines without “Name: value” are left out.")) }
        Label(String(localized: "Kept only in Swirl’s encrypted store, and sent only to \(draft.signInHost ?? "")."), systemImage: "lock")
          .font(.footnote)
          .foregroundStyle(.secondary)
      }
      .padding(.top, 8)
    } label: {
      Label("Sign In", systemImage: "person.badge.key").font(.subheadline.weight(.medium)).foregroundStyle(.secondary)
    }
    .onAppear { if draft.facts?.problem?.wantsSignIn == true { isOpen = true } }
  }
}

/// The category for new web downloads, or what its rules say: the server's while one is shown.
struct WebCategoryRow: View {
  @Environment(TorrentStore.self) private var store
  @Binding var category: String?

  var body: some View {
    Picker(selection: $category) {
      Text("Automatic").tag(String?.none)
      ForEach(store.shownCategories.categories) { Text($0.name).tag(Optional($0.id)) }
    } label: {
      Text("Category")
    }
    .pickerStyle(.menu)
    .frame(minHeight: Metrics.touch)
  }
}

/// A page whose linked files wait to be chosen by kind, after it was opened, pasted or shared somewhere else in Swirl.
struct PageOfferCard: View {
  @Environment(WebDownloadStore.self) private var web
  let offer: PageOffer
  @State private var kinds: Set<ContentKind> = []
  @State private var problem: String?
  @State private var isAdding = false

  var body: some View {
    let chosen = offer.links.links(of: kinds)
    VStack(alignment: .leading, spacing: 16) {
      HStack(spacing: 12) {
        Image(systemName: LinkFacts.Kind.page.symbol).font(.title3).foregroundStyle(.tint).frame(width: 28).accessibilityHidden(true)
        VStack(alignment: .leading, spacing: 2) {
          Text(LinkFacts.Kind.page.title).font(.subheadline.weight(.semibold))
          Text(offer.page.host(percentEncoded: false) ?? offer.page.absoluteString).font(.caption).foregroundStyle(.secondary).lineLimit(1)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .accessibilityElement(children: .combine)
        Button {
          Motion.run { web.dismissOffer() }
        } label: {
          Label("Dismiss", systemImage: "xmark.circle.fill").labelStyle(.iconOnly).font(.title3).foregroundStyle(.secondary).fingerSized()
        }
        .buttonStyle(.pressSmall)
      }
      PageKindChips(page: offer.links, selection: $kinds)
      if !chosen.isEmpty { LinksPreview(preview: LinksPreview.shorten(chosen.map(\.name)), count: chosen.count) }
      if let problem { NoticeLabel(text: problem, symbol: "xmark.octagon.fill", tint: .red) }
      HStack(spacing: 8) {
        Button("Look for Video or Audio") { web.offerToMedia() }
          .font(.subheadline.weight(.semibold))
          .fingerSized()
        Spacer(minLength: 8)
        Button {
          isAdding = true
          Task {
            do {
              try await web.takeOffer(kinds: kinds)
              Haptics.play(.success)
            } catch {
              problem = error.localizedDescription
              Haptics.play(.failure)
            }
            isAdding = false
          }
        } label: {
          Label("Download", systemImage: "arrow.down")
            .font(.headline)
            .foregroundStyle(.white)
            .padding(.horizontal, 20)
            .frame(minHeight: Metrics.touch)
            .background(Color.accentColor.gradient, in: .capsule)
            .contentShape(.capsule)
        }
        .buttonStyle(.press)
        .disabled(chosen.isEmpty || isAdding)
        .opacity(chosen.isEmpty ? 0.5 : 1)
      }
    }
    .padding(16)
    .card()
  }
}

/// In the sheet for magnet links: links to the web go to Downloads instead, which finds out what they are.
struct WebLinksNotice: View {
  @Environment(TorrentStore.self) private var store
  let text: String
  let dismiss: @MainActor () -> Void

  static func applies(to text: String) -> Bool { !LinkBatch(text: text, limit: 1_000).others.isEmpty }

  var body: some View {
    VStack(alignment: .leading, spacing: 8) {
      Text("These are links to the web. Downloads finds out what they are: files, pages, torrents, video or audio.")
      Button("Open in Downloads") {
        Haptics.play(.tick)
        store.downloadLinks(text)
        dismiss()
      }
      .fontWeight(.semibold)
      .fingerSized()
    }
  }
}

extension View {
  /// Pages whose linked files wait to be chosen come to Downloads, wherever they were opened: pasting, a link, the Share
  /// extension or Safari. Until a screen shows them, pages go to the media downloader (`WebDownloadStore.showsPageOffers`).
  func showsPageOffers() -> some View { modifier(PageOfferFollower()) }
}

private struct PageOfferFollower: ViewModifier {
  @Environment(WebDownloadStore.self) private var web
  @Environment(Navigator.self) private var navigator

  func body(content: Content) -> some View {
    content
      .onAppear {
        web.showsPageOffers = true
        if web.pageOffer != nil { navigator.open(.media) }
      }
      .onChange(of: web.pageOffer?.id) { _, id in if id != nil { navigator.open(.media) } }
  }
}
