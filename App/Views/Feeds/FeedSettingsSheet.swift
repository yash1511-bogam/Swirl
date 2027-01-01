import SwiftUI
import TorrentEngine

/// One feed's own settings: how often it's looked at and what the last looks found, and its login, which goes into the
/// encrypted store and only ever to the feed's own site.
struct FeedSettingsSheet: View {
  @Environment(FeedStore.self) private var feeds
  @Environment(TorrentStore.self) private var store
  @Environment(\.dismiss) private var dismiss
  let feedID: UUID
  @State private var username = ""
  @State private var password = ""
  @State private var cookie = ""
  @State private var loginProblem: String?
  @State private var isSaving = false
  @State private var isUnsubscribing = false

  /// The breaks to choose from, between the shortest and the longest that Swirl allows (`FeedSchedule`).
  static let choices: [TimeInterval] = [300, 600, 900, 1_800, 3_600, 2 * 3_600, 3 * 3_600, 6 * 3_600, 12 * 3_600, 24 * 3_600]

  var body: some View {
    VStack(spacing: 0) {
      if let feed = feeds.feed(feedID) {
        Form {
          aboutSection(feed)
          scheduleSection(feed)
          loginSection(feed)
        }
        .formStyle(.grouped)
      } else {
        ContentUnavailableView("This Feed Was Removed", systemImage: "dot.radiowaves.up.forward")
          .frame(maxHeight: .infinity)
      }
      Divider()
      HStack {
        Button("Unsubscribe…", role: .destructive) { isUnsubscribing = true }
          .disabled(feeds.feed(feedID) == nil || !feeds.canChange)
        Spacer()
        Button("Done") { dismiss() }
          .keyboardShortcut(.defaultAction)
      }
      .padding()
    }
    .frame(minWidth: 500, idealWidth: 560, minHeight: 480, idealHeight: 620)
    .confirmationDialog(
      "Unsubscribe from “\(feeds.feed(feedID)?.title ?? "")”?", isPresented: $isUnsubscribing
    ) {
      Button("Unsubscribe", role: .destructive) {
        feeds.remove(feedID)
        store.sidebarSelection = .feeds
        dismiss()
      }
      Button("Cancel", role: .cancel) {}
    } message: {
      Text("Its items go, and rules that only read it are turned off. What was downloaded stays.")
    }
  }

  // MARK: Sections

  private func aboutSection(_ feed: Feed) -> some View {
    Section {
      LabeledContent("Name") { Text(verbatim: feed.title).textSelection(.enabled) }
      LabeledContent("Address") {
        HStack(spacing: 6) {
          Text(verbatim: Self.shown(feed.url))
            .lineLimit(1)
            .truncationMode(.middle)
            .textSelection(.enabled)
            .help(Self.shown(feed.url))
          Button("Copy Address", systemImage: "doc.on.doc") {
            NSPasteboard.general.clearContents()
            NSPasteboard.general.setString(Self.shown(feed.url), forType: .string)
          }
          .labelStyle(.iconOnly)
          .buttonStyle(.borderless)
          .help("Copy Address")
        }
      }
      if let homepage = feed.homepage {
        LabeledContent("Website") {
          Button("Open Website") { NSWorkspace.shared.open(homepage) }
        }
      }
    }
  }

  private func scheduleSection(_ feed: Feed) -> some View {
    Section {
      Picker("How often", selection: Binding(get: { feed.interval }, set: { feeds.setInterval(feed.id, $0) })) {
        Text("Every \(FeedRuleWords.duration(FeedSchedule.usual)) (usual)").tag(TimeInterval?.none)
        ForEach(Self.intervals(including: feed.interval), id: \.self) { Text("Every \(FeedRuleWords.duration($0))").tag(TimeInterval?.some($0)) }
      }
      .disabled(!feeds.canChange)
      LabeledContent("Last looked") {
        if let date = feed.lastChecked { Text(date, format: .relative(presentation: .named)) } else { Text("Not yet") }
      }
      if let date = feed.nextRefresh, feed.lastChecked != nil {
        LabeledContent("Next look") { Text(date, format: .dateTime.hour().minute()) }
      }
      if let problem = feed.problem {
        ProblemLabel(text: problem)
      }
      HStack {
        Spacer()
        if feeds.refreshing.contains(feed.id) { ProgressView().controlSize(.small) }
        Button("Refresh Now") { Task { await feeds.refresh(feed.id) } }
          .disabled(feeds.refreshing.contains(feed.id) || !feeds.canMark)
      }
    } header: {
      Text("New Items")
    } footer: {
      VStack(alignment: .leading, spacing: 4) {
        let chosen = min(max(feed.interval ?? FeedSchedule.usual, FeedSchedule.shortest), FeedSchedule.longest)
        if feed.refreshInterval > chosen {
          Text("The feed asks not to be looked at more often than every \(FeedRuleWords.duration(feed.refreshInterval)), and Swirl keeps to that.")
        }
        if let until = feed.retryAfter, until > .now {
          Text("The site asked Swirl to wait until \(until.formatted(date: .omitted, time: .shortened)).")
        }
        if (feed.failures ?? 0) > 0 {
          Text("After an error, Swirl waits twice as long each time, up to a day.")
        }
        if feed.skipHours != nil || feed.skipDays != nil {
          Text("The feed names hours or days when nothing changes, and Swirl doesn’t look then.")
        }
        Text("Swirl only asks the site what changed since the last look.")
      }
      .foregroundStyle(.secondary)
    }
  }

  private func loginSection(_ feed: Feed) -> some View {
    let hasLogin = feed.hasLogin == true
    return Section {
      LabeledContent("Login") {
        if hasLogin { Label("Saved", systemImage: "lock.fill") } else { Text("None") }
      }
      TextField("User name", text: $username)
        .textContentType(.username)
        .autocorrectionDisabled()
      SecureField("Password", text: $password, prompt: hasLogin ? Text("Unchanged") : nil)
      SecureField("Cookie", text: $cookie, prompt: hasLogin ? Text("Unchanged") : Text(verbatim: "uid=…; pass=…"))
      if !FeedLogin.maySend(to: feed.url) {
        ProblemLabel(text: FeedFailure.loginNeedsHTTPS.localizedDescription, isWarning: true)
      }
      if let problem = loginProblem ?? feeds.loginProblem {
        ProblemLabel(text: problem)
      }
      HStack {
        Spacer()
        if isSaving { ProgressView().controlSize(.small) }
        if hasLogin {
          Button("Remove Login", role: .destructive) { removeLogin() }
            .disabled(isSaving)
        }
        Button("Save Login") { saveLogin() }
          .disabled(isSaving || (username.isEmpty && password.isEmpty && cookie.isEmpty))
      }
    } header: {
      Text("Login")
    } footer: {
      Text("For feeds that need one. It’s kept in Swirl’s encrypted store, and only sent to the feed’s own site, over HTTPS or within your own network. A password or cookie you leave empty stays as it was; the user name is always the one typed here.")
        .foregroundStyle(.secondary)
    }
    .disabled(!feeds.canChange)
  }

  // MARK: Doing

  private func saveLogin() {
    isSaving = true
    loginProblem = nil
    let typed = (username, password, cookie)
    Task {
      defer { isSaving = false }
      do {
        try await feeds.setLogin(feedID, username: typed.0, password: typed.1, cookie: typed.2)
        password = ""
        cookie = ""
      } catch {
        loginProblem = error.localizedDescription
      }
    }
  }

  private func removeLogin() {
    isSaving = true
    loginProblem = nil
    Task {
      defer { isSaving = false }
      do {
        try await feeds.removeLogin(feedID)
        username = ""
        password = ""
        cookie = ""
      } catch {
        loginProblem = error.localizedDescription
      }
    }
  }

  private static func intervals(including value: TimeInterval?) -> [TimeInterval] {
    guard let value, !choices.contains(value) else { return choices }
    return (choices + [value]).sorted()
  }

  /// The address without a user name or password in it, which belong in the login.
  static func shown(_ url: URL) -> String {
    guard var parts = URLComponents(url: url, resolvingAgainstBaseURL: false), parts.user != nil || parts.password != nil else { return url.absoluteString }
    parts.user = nil
    parts.password = nil
    return parts.string ?? url.absoluteString
  }
}
