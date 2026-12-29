import SwiftUI

/// At the top of Settings, once there's a newer version.
struct UpdateNotice: View {
  @Environment(AppModel.self) private var app
  let release: AppRelease

  var body: some View {
    Section {
      VStack(alignment: .leading, spacing: 14) {
        HStack(spacing: 12) {
          Image(systemName: "arrow.down.circle.fill").font(.title2).foregroundStyle(.green).accessibilityHidden(true)
          VStack(alignment: .leading, spacing: 2) {
            Text("Update Available").font(.headline)
            Text("Version \(release.version)").font(.subheadline).foregroundStyle(.secondary)
          }
        }
        .accessibilityElement(children: .combine)
        GetUpdate(release: release).buttonStyle(.borderedProminent)
      }
      .padding(.vertical, 4)
      WhatsNew()
    } footer: {
      UpdateWay()
    }
    .listRowBackground(Color.cardFill)
  }
}

/// The same in General, where one can also look for one.
struct UpdateSettings: View {
  @Environment(AppModel.self) private var app

  var body: some View {
    @Bindable var updates = app.updates
    Section {
      Toggle("Automatically check for updates", isOn: $updates.checksAutomatically)
      VStack(alignment: .leading, spacing: 14) {
        VStack(alignment: .leading, spacing: 2) {
          state
          if let date = updates.lastCheck {
            Text("Last checked \(date.formatted(.relative(presentation: .named)))").font(.footnote).foregroundStyle(.secondary)
          }
        }
        .accessibilityElement(children: .combine)
        if let release = updates.available {
          GetUpdate(release: release).buttonStyle(.borderedProminent)
        } else {
          Button {
            Task { await updates.check(isAsked: true) }
          } label: {
            Text("Check for Updates…").frame(maxWidth: .infinity, minHeight: 30)
          }
          .buttonStyle(.bordered)
          .disabled(updates.isChecking)
        }
      }
      .padding(.vertical, 4)
      WhatsNew()
    } header: {
      Text("Software Update")
    } footer: {
      UpdateWay()
    }
  }

  @ViewBuilder private var state: some View {
    if let release = app.updates.available {
      Text("Update Available")
      Text("Version \(release.version)").font(.subheadline).foregroundStyle(.secondary)
    } else if app.updates.isChecking {
      Text("Checking for updates…")
    } else if case .failed(let reason) = app.updates.answer {
      Text("Couldn’t Check for Updates")
      Text(reason).font(.subheadline).foregroundStyle(.secondary)
    } else if app.updates.answer == .current {
      Text("You’re Up to Date")
      Text("Swirl \(Bundle.main.shortVersion) is the latest version.").font(.subheadline).foregroundStyle(.secondary)
    } else {
      Text("Version \(Bundle.main.shortVersion)")
    }
  }
}

/// What the newer versions bring, once somebody opens it. It's a part of the list, so everything below makes room for it.
private struct WhatsNew: View {
  @Environment(AppModel.self) private var app

  var body: some View {
    let releases = app.updates.newer.filter { !$0.changes.isEmpty }
    if !releases.isEmpty {
      DisclosureGroup("What’s New") {
        ForEach(releases, id: \.version) { release in
          VStack(alignment: .leading, spacing: 10) {
            // With just one, its version is right above.
            if releases.count > 1 { Text("Version \(release.version)").font(.footnote).foregroundStyle(.secondary) }
            ForEach(Array(release.changes.enumerated()), id: \.offset) { _, change in
              switch change.kind {
              case .title: words(change).font(.headline)
              case .text: words(change)
              case .point:
                HStack(alignment: .firstTextBaseline, spacing: 8) {
                  Text(verbatim: "•").foregroundStyle(.secondary).accessibilityHidden(true)
                  words(change)
                }
              }
            }
          }
          .font(.subheadline)
          .fixedSize(horizontal: false, vertical: true)
          .frame(maxWidth: .infinity, alignment: .leading)
          .padding(.vertical, 4)
          .accessibilityElement(children: .combine)
        }
      }
    }
  }

  private func words(_ change: AppRelease.Change) -> Text {
    Text((try? AttributedString(markdown: change.text, options: .init(interpretedSyntax: .inlineOnlyPreservingWhitespace))) ?? AttributedString(change.text))
  }
}

private struct GetUpdate: View {
  @Environment(AppModel.self) private var app
  let release: AppRelease

  var body: some View {
    Button {
      app.updates.get(release)
    } label: {
      Group {
        if let helper = app.updates.helper { Text("Update with \(helper.name)") } else { Text("Get Update") }
      }
      .fontWeight(.semibold)
      .frame(maxWidth: .infinity, minHeight: 30)
    }
  }
}

/// How a new version comes onto this device.
private struct UpdateWay: View {
  @Environment(AppModel.self) private var app

  var body: some View {
    if let helper = app.updates.helper {
      Text("\(helper.name) downloads and installs the new version. Your transfers and settings stay as they are.")
    } else {
      Text("Apps can’t install their own updates on iPhone and iPad. Download the new version, and install it the way you installed this one.")
    }
  }
}
