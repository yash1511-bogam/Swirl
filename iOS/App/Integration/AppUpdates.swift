import Foundation
import Observation
import UIKit

/// Finds newer versions of Swirl on GitHub. iOS lets no app replace itself, so this only leads to the new version: into AltStore or SideStore if
/// Swirl came from there, and otherwise to its page. A build without `UPDATE_GITHUB_REPOSITORY`, such as one for the App Store, never looks.
@Observable
@MainActor
final class AppUpdates {
  typealias Helper = UpdateHandOver.Helper

  enum Answer: Equatable { case current, failed(String) }

  private(set) var available: AppRelease?
  /// Every version that's newer than this one, the newest first, for what's new in them.
  private(set) var newer: [AppRelease] = []
  private(set) var isChecking = false
  /// What came of looking because someone asked for it.
  private(set) var answer: Answer?
  private(set) var lastCheck = UserDefaults.standard.object(forKey: AppUpdates.lastCheckKey) as? Date
  var checksAutomatically = UserDefaults.standard.object(forKey: AppUpdates.automaticKey) as? Bool ?? true {
    didSet { UserDefaults.standard.set(checksAutomatically, forKey: Self.automaticKey) }
  }

  @ObservationIgnored private let repository = Bundle.main.object(forInfoDictionaryKey: "UpdateRepository") as? String ?? ""
  @ObservationIgnored private var hasChecked = false
  private static let lastCheckKey = "lastUpdateCheck", automaticKey = "checksForUpdates"
  private static let interval: TimeInterval = 6 * 60 * 60

  var isOffered: Bool { !repository.isEmpty }
  var helper: Helper? { Helper.allCases.first { URL(string: $0.rawValue + "://").map(UIApplication.shared.canOpenURL) ?? false } }

  /// Looks when Swirl was started, and then if it hasn't for a while.
  func checkSometimes() {
    guard isOffered, checksAutomatically, !hasChecked || Date.now.timeIntervalSince(lastCheck ?? .distantPast) > Self.interval else { return }
    Task { await check() }
  }

  func check(isAsked: Bool = false) async {
    guard isOffered, !isChecking else { return }
    isChecking = true
    defer { isChecking = false }
    if isAsked { answer = nil }
    do {
      let releases = try await ReleaseChecker.all(in: repository, file: ".ipa")
      hasChecked = true
      lastCheck = .now
      UserDefaults.standard.set(lastCheck, forKey: Self.lastCheckKey)
      let installed = Self.installed
      newer = releases.filter { $0.isNewer(than: installed.version, build: installed.build) }
      available = newer.first
      if isAsked, available == nil { answer = .current }
    } catch {
      if isAsked { answer = .failed(error.localizedDescription) }
    }
  }

  /// The version that runs, and its build.
  private static var installed: (version: String, build: Int) {
    (Bundle.main.shortVersion, (Bundle.main.infoDictionary?["CFBundleVersion"] as? String).flatMap { Int($0) } ?? 0)
  }

  /// Opens what can install the new version, or the page it's on. One that isn't newer than this one is never handed over.
  func get(_ release: AppRelease) {
    let installed = Self.installed
    switch UpdateHandOver.way(to: release, installed: installed.version, build: installed.build, helper: helper) {
    case .helper(let link)?: UIApplication.shared.open(link) { if !$0 { UIApplication.shared.open(release.page) } }
    case .page(let page)?: UIApplication.shared.open(page)
    case nil:
      newer.removeAll { !$0.isNewer(than: installed.version, build: installed.build) }
      available = newer.first
    }
  }

  #if DEBUG
  func show(_ release: AppRelease?) {
    available = release
    newer = release.map { [$0] } ?? []
    hasChecked = true
    lastCheck = .now
  }
  #endif
}
