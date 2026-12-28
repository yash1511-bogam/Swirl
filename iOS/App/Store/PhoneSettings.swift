import Foundation
import Observation

/// What a swipe across a transfer can do.
enum SwipeChoice: String, CaseIterable, Identifiable {
  case pauseResume, forceStart, moveToTop, verify, copyMagnetLink, showInFiles, remove, removeWithData, nothing

  var id: String { rawValue }

  var title: String {
    switch self {
    case .pauseResume: String(localized: "Pause or Resume")
    case .forceStart: String(localized: "Force Start")
    case .moveToTop: String(localized: "Move to Top")
    case .verify: String(localized: "Verify Local Data")
    case .copyMagnetLink: String(localized: "Copy Magnet Link")
    case .showInFiles: String(localized: "Show in Files")
    case .remove: String(localized: "Remove")
    case .removeWithData: String(localized: "Remove and Delete Data")
    case .nothing: String(localized: "Nothing")
    }
  }

  var symbol: String {
    switch self {
    case .pauseResume: "playpause.fill"
    case .forceStart: "forward.end.fill"
    case .moveToTop: "arrow.up.to.line"
    case .verify: "checkmark.circle"
    case .copyMagnetLink: "link"
    case .showInFiles: "folder"
    case .remove: "trash"
    case .removeWithData: "trash.fill"
    case .nothing: "nosign"
    }
  }
}

/// How transfers are ordered, in place of the Mac's column headers.
enum TransferSort: String, CaseIterable, Identifiable {
  case queue, name, progress, priority, status, size, downloadRate, uploadRate, eta, seeds, peers, ratio, uploaded, added

  var id: String { rawValue }

  var title: String {
    switch self {
    case .queue: String(localized: "Queue")
    case .name: String(localized: "Name")
    case .progress: String(localized: "Progress")
    case .priority: String(localized: "Priority")
    case .status: String(localized: "Status")
    case .size: String(localized: "Size")
    case .downloadRate: String(localized: "Download")
    case .uploadRate: String(localized: "Upload")
    case .eta: String(localized: "ETA")
    case .seeds: String(localized: "Seeds")
    case .peers: String(localized: "Peers")
    case .ratio: String(localized: "Ratio")
    case .uploaded: String(localized: "Uploaded")
    case .added: String(localized: "Added")
    }
  }

  var symbol: String {
    switch self {
    case .queue: "list.number"
    case .name: "textformat"
    case .progress: "chart.bar.fill"
    case .priority: "chevron.up.2"
    case .status: "circle.dotted"
    case .size: "externaldrive"
    case .downloadRate: "arrow.down"
    case .uploadRate: "arrow.up"
    case .eta: "clock"
    case .seeds: "leaf"
    case .peers: "person.2"
    case .ratio: "arrow.up.arrow.down"
    case .uploaded: "square.and.arrow.up"
    case .added: "calendar"
    }
  }
}

/// The hand whose thumb reaches the menu and the buttons that are used most.
enum Hand: String, CaseIterable, Identifiable {
  case left, right

  var id: String { rawValue }
  var title: String {
    switch self {
    case .left: String(localized: "Left", comment: "The preferred hand")
    case .right: String(localized: "Right", comment: "The preferred hand")
    }
  }
}

/// Preferences that only make sense on a phone or iPad. Everything else is in `AppSettings`, as on the Mac.
@Observable
@MainActor
final class PhoneSettings {
  @ObservationIgnored private let defaults = UserDefaults.standard

  var usesMobileData: Bool { didSet { defaults.set(usesMobileData, forKey: "usesMobileData") } }
  var pausesOnLowBattery: Bool { didSet { defaults.set(pausesOnLowBattery, forKey: "pausesOnLowBattery") } }
  var continuesInBackground: Bool { didSet { defaults.set(continuesInBackground, forKey: "continuesInBackground") } }
  var keepsScreenOn: Bool { didSet { defaults.set(keepsScreenOn, forKey: "keepsScreenOn") } }
  var showsBadge: Bool { didSet { defaults.set(showsBadge, forKey: "showsBadge") } }
  // The switch is as old as the app. The rest came later and starts out as it was before.
  var haptics: Bool { didSet { defaults.set(haptics, forKey: "haptics"); applyHaptics() } }
  var hapticStrength: HapticStrength { didSet { defaults.set(hapticStrength.rawValue, forKey: "hapticStrength"); applyHaptics() } }
  /// The kinds that are felt.
  var hapticKinds: Set<HapticKind> { didSet { defaults.set(hapticKinds.map(\.rawValue).sorted(), forKey: "hapticKinds"); applyHaptics() } }
  /// What swiping right and left does when the finger goes all the way.
  var swipeRight: SwipeChoice { didSet { defaults.set(swipeRight.rawValue, forKey: "swipeRight") } }
  var swipeLeft: SwipeChoice { didSet { defaults.set(swipeLeft.rawValue, forKey: "swipeLeft") } }
  var hand: Hand { didSet { defaults.set(hand.rawValue, forKey: "hand") } }
  var firstTab: AppTab { didSet { defaults.set(firstTab.rawValue, forKey: "firstTab") } }
  var greets: Bool { didSet { defaults.set(greets, forKey: "greets") } }
  var sort: TransferSort { didSet { defaults.set(sort.rawValue, forKey: "transferSort") } }
  var sortsDescending: Bool { didSet { defaults.set(sortsDescending, forKey: "transferSortDescending") } }

  init() {
    let defaults = self.defaults
    func bool(_ key: String, _ fallback: Bool) -> Bool { defaults.object(forKey: key) as? Bool ?? fallback }
    func choice<Value: RawRepresentable<String>>(_ key: String, _ fallback: Value) -> Value {
      defaults.string(forKey: key).flatMap { Value(rawValue: $0) } ?? fallback
    }
    usesMobileData = bool("usesMobileData", true)
    pausesOnLowBattery = bool("pausesOnLowBattery", false)
    continuesInBackground = bool("continuesInBackground", true)
    keepsScreenOn = bool("keepsScreenOn", true)
    showsBadge = bool("showsBadge", true)
    haptics = bool("haptics", true)
    hapticStrength = choice("hapticStrength", .standard)
    hapticKinds = defaults.stringArray(forKey: "hapticKinds").map { Set($0.compactMap(HapticKind.init)) } ?? Set(HapticKind.allCases)
    swipeRight = choice("swipeRight", .pauseResume)
    swipeLeft = choice("swipeLeft", .remove)
    hand = choice("hand", .right)
    firstTab = choice("firstTab", .transfers)
    greets = bool("greets", true)
    sort = choice("transferSort", .queue)
    sortsDescending = bool("transferSortDescending", false)
    applyHaptics()
  }

  private func applyHaptics() {
    Haptics.shared.configure(isOn: haptics, strength: hapticStrength, kinds: hapticKinds)
    // The Share sheet has settings of its own and only plays results.
    UserDefaults(suiteName: SharedFolder.group)?.set(haptics && hapticKinds.contains(.results), forKey: SharedInbox.hapticsKey)
  }
}
