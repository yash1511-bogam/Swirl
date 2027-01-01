import SwiftUI

/// Swirl's built-in help, opened from the Help menu.
struct HelpView: View {
  var body: some View {
    Form {
      CardSection("Adding Transfers") {
        HelpTopic("Torrent files", "Choose File › Open Torrent File, or drag files into the window.")
        HelpTopic("Magnet links", "Choose File › Add Magnet Link, or paste a link into the transfer list.")
        HelpTopic("RSS feeds", "Choose File › Add RSS Feed to follow new torrents as they’re published.")
        HelpTopic("Video and audio", "Choose Downloads in the sidebar, paste a link, then choose a format and quality.")
        HelpTopic("Files from the web", "Paste links to files in Downloads, also lists and numbered series like file[001-100].zip. A page’s files can be chosen by kind.")
        HelpTopic("From other apps", "Choose Share in any app, and then Swirl. Videos, songs and links go to Downloads, where you choose what to do with them.")
      }
      CardSection("Categories") {
        HelpTopic(
          "Where transfers go",
          "A category keeps a place, limits, seeding goals and what happens once a transfer is finished. Set them up in Settings › Categories, with rules that choose one for what you add.")
        HelpTopic("Many at once", "Select transfers and choose Transfers › Category › Move to Category or Edit Transfers. Edit › Undo puts them back.")
      }
      CardSection("Backups") {
        HelpTopic("Back up", "Choose File › Back Up Now. With a password, the backup also keeps your cloud connections and passwords.")
        HelpTopic("Restore or move in", "Choose File › Restore from Backup, or File › Move In from Another App for qBittorrent, Transmission, Deluge and µTorrent.")
      }
      CardSection("Menu Bar") {
        HelpTopic("Click the icon", "See speeds and active transfers, and pause or resume everything.")
        HelpTopic("Right-click the icon", "Add transfers, limit speeds, or open Settings.")
        HelpTopic(
          "Live Activity",
          "A ring in the menu bar fills up while transfers download or upload. Point at it to see the time that’s left, and click it for the speeds and Pause. Turn it off in Settings › Appearance.")
      }
      CardSection("If Downloads Are Slow") {
        HelpTopic("Check for limits", "Make sure Transfers › Alternative Speed Limits is off, and review Settings › Bandwidth.")
        HelpTopic("Find more peers", "Select a transfer and choose Transfers › Ask Trackers for More Peers.")
        HelpTopic("Raise its priority", "Choose Transfers › Priority to give a transfer more of the available bandwidth.")
      }
      CardSection("Keyboard Shortcuts") {
        LabeledContent("Open torrent file", value: "⌘O")
        LabeledContent("Add magnet link", value: "⌘U")
        LabeledContent("Download video or audio", value: "⌘D")
        LabeledContent("Find transfers", value: "⌘F")
        LabeledContent("Resume or pause selected", value: String(localized: "⌘R or ⌘."))
        LabeledContent("Resume or pause all", value: String(localized: "⌥⌘R or ⌥⌘."))
        LabeledContent("Show or hide sidebar", value: "⌃⌘S")
        LabeledContent("Show or hide inspector", value: "⌥⌘I")
        LabeledContent("Remove selected", value: "⌘⌫")
        LabeledContent("Move to category", value: "⌃⌘M")
        LabeledContent("Edit selected transfers", value: "⌥⌘E")
      }
      DiagnosticsHelpSection()
    }
    .formStyle(.grouped)
    .scrollContentBackground(.hidden)
    .cardSections()
    .belowTitleBar()
    .glassWindow()
    .frame(minWidth: 420, idealWidth: 480, minHeight: 400, idealHeight: 640)
  }
}

private struct HelpTopic: View {
  let title: LocalizedStringKey
  let detail: LocalizedStringKey

  init(_ title: LocalizedStringKey, _ detail: LocalizedStringKey) {
    self.title = title
    self.detail = detail
  }

  var body: some View {
    VStack(alignment: .leading, spacing: 2) {
      Text(title)
      Text(detail)
        .font(.callout)
        .foregroundStyle(.secondary)
    }
    .accessibilityElement(children: .combine)
  }
}
