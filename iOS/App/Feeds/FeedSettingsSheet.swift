import SwiftUI
import TorrentEngine

/// A feed's own settings: how often it's looked at, its login, the rules that read it, and what went wrong the last time.
/// The password and cookie are never shown again, so fields that are left empty keep what's saved.
struct FeedSettingsSheet: View {
  @Environment(FeedStore.self) private var feeds
  @Environment(Navigator.self) private var navigator
  @Environment(\.dismiss) private var dismiss
  let feed: Feed
  @State private var username = ""
  @State private var password = ""
  @State private var cookie = ""
  @State private var isSaving = false
  @State private var loginProblem: String?
  @State private var isUnsubscribing = false
  @State private var isRemovingLogin = false
  @State private var editing: FeedRule?

  /// Every 30 minutes is the usual, which has a choice of its own.
  private static let intervals: [TimeInterval] = [5 * 60, 10 * 60, 15 * 60, 3_600, 2 * 3_600, 3 * 3_600, 6 * 3_600, 12 * 3_600, 24 * 3_600]

  var body: some View {
    let feed = feeds.feed(self.feed.id) ?? self.feed
    NavigationStack {
      Form {
        Group {
          status(feed)
          interval(feed)
          login(feed)
          rules(feed)
          Section {
            Button("Unsubscribe", role: .destructive) {
              Haptics.play(.warning)
              isUnsubscribing = true
            }
            .disabled(!feeds.canChange)
          }
        }
        .listRowBackground(Color.cardFill)
      }
      .canvasForm()
      .scrollDismissesKeyboard(.interactively)
      .navigationTitle(feed.title)
      .navigationBarTitleDisplayMode(.inline)
      .toolbar { ToolbarItem(placement: .confirmationAction) { Button("Done", systemImage: "checkmark") { dismiss() } } }
      .barsOnTop()
    }
    .presentationDetents([.large])
    .whenOpened { username = feeds.savedLoginName(for: feed.id) ?? "" }
    .sheet(item: $editing) { rule in FeedRuleEditor(rule: rule, isNew: feeds.rules.rule(rule.id) == nil) }
    .confirmationDialog(String(localized: "Unsubscribe from “\(feed.title)”?"), isPresented: $isUnsubscribing, titleVisibility: .visible) {
      Button("Unsubscribe", role: .destructive) {
        Motion.run { feeds.remove(feed.id) }
        dismiss()
      }
    } message: {
      Text("Its items go, and rules that only read it are turned off. What was downloaded stays.")
    }
    .confirmationDialog("Remove the login of this feed?", isPresented: $isRemovingLogin, titleVisibility: .visible) {
      Button("Remove Login", role: .destructive) { removeLogin(feed.id) }
    }
  }

  // MARK: Parts

  private func status(_ feed: Feed) -> some View {
    let isRefreshing = feeds.refreshing.contains(feed.id)
    return Section {
      VStack(alignment: .leading, spacing: 2) {
        Text("Address")
        Text(verbatim: feed.url.absoluteString).font(.footnote).foregroundStyle(.secondary).lineLimit(3).textSelection(.enabled)
      }
      .accessibilityElement(children: .combine)
      Button("Copy Address", systemImage: "document.on.document") {
        UIPasteboard.general.string = feed.url.absoluteString
        Haptics.play(.success)
        navigator.say(String(localized: "Copied"), symbol: "document.on.document")
      }
      if let page = feed.homepage { Link(destination: page) { Label("Open the Website", systemImage: "safari") } }
      if let date = feed.lastChecked { LabeledContent("Last Looked", value: date.formatted(.relative(presentation: .named))) }
      if let next = feed.nextRefresh {
        LabeledContent("Next Look", value: next <= .now ? String(localized: "Now") : next.formatted(.relative(presentation: .named)))
      }
      if let problem = feed.problem { NoticeLabel(text: problem) }
      if let failures = feed.failures, failures > 0 {
        Text("After an error, Swirl waits twice as long each time, up to a day.").font(.footnote).foregroundStyle(.secondary)
      }
      if let retry = feed.retryAfter, retry > .now {
        Text("The site asked Swirl to wait until \(FeedRuleWords.moment(retry)).").font(.footnote).foregroundStyle(.secondary)
      }
      Button {
        Haptics.play(.tick)
        let id = feed.id
        Task { await feeds.refresh(id) }
      } label: {
        HStack {
          Label("Refresh Now", systemImage: "arrow.clockwise")
          if isRefreshing {
            Spacer()
            ProgressView()
          }
        }
      }
      .disabled(isRefreshing || !feeds.canMark)
    } header: {
      Text("Feed")
    }
  }

  private func interval(_ feed: Feed) -> some View {
    Section {
      Picker("Look for New Items", selection: Binding(get: { feed.interval }, set: { feeds.setInterval(feed.id, $0) }).felt) {
        Text("Every \(FeedRuleWords.duration(FeedSchedule.usual)) (usual)").tag(TimeInterval?.none)
        ForEach(Self.intervals, id: \.self) { Text("Every \(FeedRuleWords.duration($0))").tag(Optional($0)) }
        if let own = feed.interval, !Self.intervals.contains(own) { Text("Every \(FeedRuleWords.duration(own))").tag(Optional(own)) }
      }
      .disabled(!feeds.canChange)
    } footer: {
      VStack(alignment: .leading, spacing: 8) {
        if let asked = feed.askedInterval, asked > (feed.interval ?? FeedSchedule.usual) {
          Text("The feed asks not to be looked at more often than every \(FeedRuleWords.duration(min(asked, FeedSchedule.longestAsked))), and Swirl keeps to that.")
        }
        if !(feed.skipHours ?? []).isEmpty || !(feed.skipDays ?? []).isEmpty {
          Text("The feed names hours or days when nothing changes, and Swirl doesn’t look then.")
        }
        Text("Swirl only asks what changed. While Swirl is closed, iOS wakes it now and then to look.")
      }
    }
  }

  private func login(_ feed: Feed) -> some View {
    let hasLogin = feed.hasLogin == true
    return Section {
      if let problem = feeds.loginProblem { NoticeLabel(text: problem) }
      if !FeedLogin.maySend(to: feed.url) {
        NoticeLabel(text: String(localized: "Logins only go over HTTPS, and this feed’s address doesn’t use it."))
      }
      TextField("User Name", text: $username)
        .textContentType(.username)
        .textInputAutocapitalization(.never)
        .autocorrectionDisabled()
      SecureField("Password", text: $password, prompt: Text(hasLogin ? "Saved" : "Password"))
        .textContentType(.password)
      SecureField("Cookie", text: $cookie, prompt: Text(hasLogin ? "Saved" : "Optional"))
        .textInputAutocapitalization(.never)
        .autocorrectionDisabled()
      if let loginProblem { NoticeLabel(text: loginProblem) }
      Button {
        saveLogin(feed.id)
      } label: {
        HStack {
          Text("Save Login")
          if isSaving {
            Spacer()
            ProgressView()
          }
        }
      }
      .disabled(isSaving || (username.isEmpty && password.isEmpty && cookie.isEmpty))
      if hasLogin {
        Button("Remove Login", role: .destructive) {
          Haptics.play(.warning)
          isRemovingLogin = true
        }
      }
    } header: {
      Text("Login")
    } footer: {
      Text("Kept in Swirl’s encrypted store and only sent to this feed’s own site. Some sites want a cookie instead of a password. A password or cookie that’s left empty stays as it was.")
    }
    .disabled(!feeds.canChange)
  }

  private func rules(_ feed: Feed) -> some View {
    let rules = feeds.rules.rules.filter { $0.reads(feed.id) }
    return Section {
      ForEach(rules) { rule in
        HStack(spacing: 12) {
          Button { editing = rule } label: {
            VStack(alignment: .leading, spacing: 2) {
              Text(rule.name).foregroundStyle(Color.primary)
              Text(rule.feeds.isEmpty ? String(localized: "All Feeds") : FeedRuleWords.conditions(of: rule))
                .font(.caption)
                .foregroundStyle(.secondary)
                .lineLimit(2)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .contentShape(.rect)
          }
          .buttonStyle(.plain)
          .accessibilityHint("Changes the rule")
          Toggle(rule.name, isOn: Binding(get: { rule.isEnabled }, set: { feeds.rules.setEnabled(rule.id, $0) })).labelsHidden()
            .disabled(!feeds.canChange)
        }
      }
      Button("New Rule for This Feed…", systemImage: "plus") { editing = .draft(reading: feed.id) }
        .disabled(feeds.rules.rules.count >= FeedRule.maximumRules || !feeds.canChange)
    } header: {
      Text("Rules")
    } footer: {
      if rules.isEmpty { Text("No rule downloads from this feed yet.") }
    }
  }

  // MARK: The login

  private func saveLogin(_ id: UUID) {
    isSaving = true
    loginProblem = nil
    let name = username, typedPassword = password, typedCookie = cookie
    Task {
      do {
        try await feeds.setLogin(id, username: name, password: typedPassword, cookie: typedCookie)
        password = ""
        cookie = ""
        Haptics.play(.success)
        navigator.say(String(localized: "Login saved"), symbol: "key")
      } catch {
        Haptics.play(.failure)
        loginProblem = error.localizedDescription
      }
      isSaving = false
    }
  }

  private func removeLogin(_ id: UUID) {
    Task {
      do {
        try await feeds.removeLogin(id)
        username = ""
        password = ""
        cookie = ""
        Haptics.play(.success)
      } catch {
        Haptics.play(.failure)
        loginProblem = error.localizedDescription
      }
    }
  }
}
