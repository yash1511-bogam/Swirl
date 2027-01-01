import CloudStorage
import SwiftUI
import TorrentEngine

/// The words, signs and colours of categories and their rules, the same wherever they're shown.
extension CategoryColour {
  var color: Color {
    switch self {
    case .plain: .secondary
    case .red: .red
    case .orange: .orange
    case .yellow: .yellow
    case .green: .green
    case .mint: .mint
    case .teal: .teal
    case .blue: .blue
    case .indigo: .indigo
    case .purple: .purple
    case .pink: .pink
    case .brown: .brown
    case .grey: .gray
    }
  }

  var name: String {
    switch self {
    case .plain: String(localized: "No Color")
    case .red: String(localized: "Red")
    case .orange: String(localized: "Orange")
    case .yellow: String(localized: "Yellow")
    case .green: String(localized: "Green")
    case .mint: String(localized: "Mint")
    case .teal: String(localized: "Teal")
    case .blue: String(localized: "Blue")
    case .indigo: String(localized: "Indigo")
    case .purple: String(localized: "Purple")
    case .pink: String(localized: "Pink")
    case .brown: String(localized: "Brown")
    case .grey: String(localized: "Gray")
    }
  }
}

extension FileKind {
  var title: String {
    switch self {
    case .video: String(localized: "Video")
    case .audio: String(localized: "Audio")
    case .image: String(localized: "Pictures")
    case .book: String(localized: "Books")
    case .document: String(localized: "Documents")
    case .archive: String(localized: "Archives")
    case .diskImage: String(localized: "Disk Images")
    case .software: String(localized: "Apps and Programs")
    case .other: String(localized: "Other Files")
    }
  }

  var symbol: String {
    switch self {
    case .video: "film"
    case .audio: "music.note"
    case .image: "photo"
    case .book: "book"
    case .document: "doc.text"
    case .archive: "archivebox"
    case .diskImage: "opticaldiscdrive"
    case .software: "shippingbox"
    case .other: "questionmark.folder"
    }
  }
}

extension TextMatch.Kind {
  var title: String {
    switch self {
    case .contains: String(localized: "Contains")
    case .doesNotContain: String(localized: "Doesn’t Contain")
    case .startsWith: String(localized: "Starts With")
    case .endsWith: String(localized: "Ends With")
    case .equals: String(localized: "Is Exactly")
    case .wildcard: String(localized: "Matches the Pattern")
    case .containsAnyWord: String(localized: "Contains Any Of")
    }
  }
}

extension GoalAction {
  var title: String {
    switch self {
    case .stop: String(localized: "Stop Seeding")
    case .remove: String(localized: "Remove from the List")
    case .removeWithFiles: String(localized: "Remove and Delete the Files")
    }
  }
}

extension NamePattern.Token {
  /// What it stands for, for VoiceOver and below the chips.
  var title: String {
    switch self {
    case .name: String(localized: "Name")
    case .category: String(localized: "Category")
    case .tracker: String(localized: "Tracker")
    case .date: String(localized: "Date Finished")
    case .year: String(localized: "Year")
    case .month: String(localized: "Month")
    case .day: String(localized: "Day")
    case .time: String(localized: "Time Finished")
    case .added: String(localized: "Date Added")
    }
  }

  var text: String { "{\(rawValue)}" }
}

/// The kinds of conditions a rule can have, for choosing one.
enum ConditionKind: String, CaseIterable, Identifiable {
  case tracker, name, size, kind, feed, watchedFolder, isPrivate

  var id: String { rawValue }

  init(_ condition: CategoryCondition) {
    switch condition {
    case .tracker: self = .tracker
    case .name: self = .name
    case .size: self = .size
    case .kind: self = .kind
    case .feed: self = .feed
    case .watchedFolder: self = .watchedFolder
    case .isPrivate: self = .isPrivate
    }
  }

  var title: String {
    switch self {
    case .tracker: String(localized: "Tracker")
    case .name: String(localized: "Name")
    case .size: String(localized: "Size")
    case .kind: String(localized: "Kind of Files")
    case .feed: String(localized: "Feed")
    case .watchedFolder: String(localized: "Watched Folder")
    case .isPrivate: String(localized: "Private or Public")
    }
  }

  var symbol: String {
    switch self {
    case .tracker: "antenna.radiowaves.left.and.right"
    case .name: "textformat"
    case .size: "scalemass"
    case .kind: "doc.on.doc"
    case .feed: "dot.radiowaves.up.forward"
    case .watchedFolder: "folder.badge.gearshape"
    case .isPrivate: "lock"
    }
  }

  /// A condition of this kind to begin with, which asks for what's most often wanted.
  var start: CategoryCondition {
    switch self {
    case .tracker: .tracker("")
    case .name: .name(TextMatch(.contains, ""))
    case .size: .size(atLeast: 1 << 30, atMost: nil)
    case .kind: .kind(.video)
    case .feed: .feed("")
    case .watchedFolder: .watchedFolder("")
    case .isPrivate: .isPrivate(true)
    }
  }
}

/// Short descriptions of what a category and its rules do, for the rows that lead to them.
@MainActor
enum CategoryWords {
  /// "Tracker: example.org", with each language's own way of putting the two together.
  static func pair(_ title: String, _ value: String) -> String { String(localized: "\(title): \(value)") }

  static func summary(of condition: CategoryCondition, feeds: [Feed], folders: [WatchedFolder]) -> String {
    let kind = ConditionKind(condition)
    switch condition {
    case .tracker(let host):
      let shown = host.trimmingCharacters(in: .whitespaces)
      return pair(kind.title, shown.isEmpty ? "—" : shown)
    case .name(let match): return pair(kind.title, String(localized: "\(match.kind.title) “\(match.text)”"))
    case .size(let least, let most): return pair(kind.title, size(least, most))
    case .kind(let files): return pair(kind.title, files.title)
    case .feed(let id): return pair(kind.title, feeds.first { $0.id.uuidString == id }?.title ?? String(localized: "None"))
    case .watchedFolder(let id): return pair(kind.title, folders.first { $0.id == id }?.name ?? String(localized: "None"))
    case .isPrivate(let isPrivate): return isPrivate ? String(localized: "Private") : String(localized: "Public")
    }
  }

  static func size(_ least: Int64?, _ most: Int64?) -> String {
    switch (least, most) {
    case let (least?, most?): String(localized: "\(Format.bytes(least)) to \(Format.bytes(most))")
    case let (least?, nil): String(localized: "At least \(Format.bytes(least))")
    case let (nil, most?): String(localized: "Up to \(Format.bytes(most))")
    case (nil, nil): String(localized: "Any size")
    }
  }

  /// What a rule asks, in one line.
  static func summary(of rule: CategoryRule, feeds: [Feed], folders: [WatchedFolder]) -> String {
    guard !rule.conditions.isEmpty else { return String(localized: "No conditions yet, so it takes nothing.") }
    let parts = rule.conditions.map { summary(of: $0, feeds: feeds, folders: folders) }.joined(separator: " · ")
    return rule.needsAll || rule.conditions.count == 1 ? parts : String(localized: "Any of these: \(parts)")
  }

  /// Where a category puts what it gets, by the folder's or the cloud folder's name.
  static func place(_ place: CategoryPlace?, cloud: CloudStore) -> String {
    switch place {
    case .folder(let path)?: FilesApp.name(of: URL(filePath: path, directoryHint: .isDirectory))
    case .cloud(let text)?: CloudLocation(text: text).map { cloud.title(of: $0) } ?? String(localized: "Removed Connection")
    case nil: String(localized: "Usual Place")
    }
  }

  /// "Films · 12 transfers", for the list of categories.
  static func summary(of category: TransferCategory, count: Int, cloud: CloudStore) -> String {
    [place(category.place, cloud: cloud), String(localized: "\(count) transfers")].joined(separator: " · ")
  }
}

/// A category's colour as a small round sign.
struct CategoryDot: View {
  let colour: CategoryColour
  var size: CGFloat = 12

  var body: some View {
    Group {
      if colour == .plain {
        Circle().strokeBorder(Color.secondary, lineWidth: 1.5)
      } else {
        Circle().fill(colour.color.gradient)
      }
    }
    .frame(width: size, height: size)
    .accessibilityHidden(true)
  }
}

/// A category's name with its colour, as it's shown in lists and menus.
struct CategoryName: View {
  let category: TransferCategory

  var body: some View {
    Label {
      Text(category.name)
    } icon: {
      CategoryDot(colour: category.colour)
    }
  }
}
