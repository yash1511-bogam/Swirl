import SwiftUI
import TorrentEngine

extension TransferPriority {
  var title: String {
    switch self {
    case .highest: String(localized: "Highest")
    case .high: String(localized: "High")
    case .normal: String(localized: "Medium")
    case .low: String(localized: "Low")
    }
  }

  var symbol: String {
    switch self {
    case .highest: "chevron.up.2"
    case .high: "chevron.up"
    case .normal: "minus"
    case .low: "chevron.down"
    }
  }

  static var ordered: [TransferPriority] { [.highest, .high, .normal, .low] }
}

extension FilePriority {
  var title: String {
    switch self {
    case .skip: String(localized: "Don’t Download")
    case .low: String(localized: "Low")
    case .normal: String(localized: "Medium")
    case .high: String(localized: "High")
    case .highest: String(localized: "Highest")
    }
  }

  var symbol: String {
    switch self {
    case .highest: "chevron.up.2"
    case .high: "chevron.up"
    case .normal: "minus"
    case .low: "chevron.down"
    case .skip: "nosign"
    }
  }

  static var downloadable: [FilePriority] { [.highest, .high, .normal, .low] }
}

extension EncryptionMode {
  var title: String {
    switch self {
    case .prefer: String(localized: "Prefer Encrypted")
    case .require: String(localized: "Require Encryption")
    case .disabled: String(localized: "Allow Unencrypted Only")
    }
  }
}
