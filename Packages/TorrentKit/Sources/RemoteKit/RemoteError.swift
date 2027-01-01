import Foundation

/// Why something from afar didn't work, in words for the person on either side.
public enum RemoteError: Error, Sendable, Hashable, LocalizedError {
  /// The server couldn't be reached at any of its addresses.
  case unreachable(String)
  /// The server's key isn't the one from pairing.
  case wrongServer
  /// The server doesn't know this device any more.
  case removed
  /// No version of the language that both speak.
  case version
  /// The pairing code or QR code is too old, or the server closed it.
  case expired
  /// The QR code was already used.
  case used
  /// The typed code didn't match.
  case wrongCode
  /// A typed code that can't be one.
  case malformedCode
  /// What was scanned isn't a pairing code of Swirl's.
  case invalidInvitation
  /// The server refused to pair for another reason.
  case pairingRefused
  /// The connection ended.
  case closed
  /// The server took too long.
  case timedOut
  /// Something that doesn't follow remote control's language.
  case invalidMessage
  /// Too many calls at once, or in a short time.
  case busy
  /// The device's rights don't include this.
  case forbidden
  /// A path outside the folders the server allows.
  case forbiddenFolder
  /// A method the server doesn't have, such as one that's newer than it.
  case unknownMethod(String)
  /// An argument that's missing or can't be used.
  case invalidArgument(String)
  /// An answer larger than the server may send.
  case tooLarge
  /// What the server's engine said.
  case failed(RemoteFailure)

  public var errorDescription: String? {
    switch self {
    case .unreachable(let why): String(localized: "Swirl couldn’t reach the server: \(why)")
    case .wrongServer:
      String(localized: "This server isn’t the one you connected to before. Its key has changed, which can mean that someone is impersonating it. If you know why it changed, remove the connection and add it again.")
    case .removed: String(localized: "This device was removed from the server. Pair it again to use it.")
    case .version: String(localized: "This server needs another version of Swirl. Update Swirl on both devices.")
    case .expired: String(localized: "This pairing code has expired. Make a new one on the server.")
    case .used: String(localized: "This pairing code was already used. Make a new one on the server.")
    case .wrongCode: String(localized: "The code doesn’t match. Check it on the server and try again.")
    case .malformedCode: String(localized: "A pairing code has eight digits.")
    case .invalidInvitation: String(localized: "This isn’t a Swirl pairing code.")
    case .pairingRefused: String(localized: "The server refused the pairing.")
    case .closed: String(localized: "The connection to the server ended.")
    case .timedOut: String(localized: "The server took too long to answer.")
    case .invalidMessage: String(localized: "The server sent something that Swirl can’t read.")
    case .busy: String(localized: "The server is busy. Try again in a moment.")
    case .forbidden: String(localized: "This device may not do that on the server.")
    case .forbiddenFolder: String(localized: "That folder isn’t one the server allows.")
    case .unknownMethod(let name): String(localized: "The server doesn’t know this function: \(name)")
    case .invalidArgument(let name): String(localized: "Missing or wrong value: \(name)")
    case .tooLarge: String(localized: "The server’s answer was too large to send.")
    case .failed(let failure): failure.message
    }
  }

  /// The code in an answer's error, which both sides agree on. Messages are only for people.
  var code: String {
    switch self {
    case .unreachable: "unreachable"
    case .wrongServer: "wrongServer"
    case .removed: "removed"
    case .version: "version"
    case .expired: "expired"
    case .used: "used"
    case .wrongCode: "wrongCode"
    case .malformedCode: "malformedCode"
    case .invalidInvitation: "invalidInvitation"
    case .pairingRefused: "pairing"
    case .closed: "closed"
    case .timedOut: "timedOut"
    case .invalidMessage: "invalidMessage"
    case .busy: "busy"
    case .forbidden: "forbidden"
    case .forbiddenFolder: "forbiddenFolder"
    case .unknownMethod: "unknownMethod"
    case .invalidArgument: "invalid"
    case .tooLarge: "tooLarge"
    case .failed(let failure): failure.code
    }
  }

  /// The error that an answer from the server stands for. The codes that RemoteKit itself uses get words in this device's own
  /// language; everything else keeps the server's.
  init(answer failure: RemoteFailure) {
    switch failure.code {
    case "busy": self = .busy
    case "forbidden": self = .forbidden
    case "forbiddenFolder": self = .forbiddenFolder
    case "unknownMethod": self = .unknownMethod(failure.detail ?? "")
    case "invalid": self = .invalidArgument(failure.detail ?? "")
    case "tooLarge": self = .tooLarge
    default: self = .failed(failure)
    }
  }

  init(_ reason: ByeReason) {
    switch reason {
    case .version: self = .version
    case .unknown, .removed: self = .removed
    case .expired: self = .expired
    case .used: self = .used
    case .wrongCode: self = .wrongCode
    case .pairing: self = .pairingRefused
    case .limits: self = .busy
    case .invalid: self = .invalidMessage
    case .timeout: self = .timedOut
    case .shutdown, .leaving: self = .closed
    }
  }
}

/// An error in an answer: a code that both sides agree on, words for people, and sometimes a detail, such as what to say yes to.
public struct RemoteFailure: Error, Sendable, Hashable {
  public var code: String
  public var message: String
  public var detail: String?

  public init(code: String, message: String, detail: String? = nil) {
    self.code = code
    self.message = message
    self.detail = detail
  }

  /// Any error, the way the Android bridge reports it: its case's name as the code.
  public init(_ error: any Error) {
    if let failure = error as? RemoteFailure {
      self.init(code: failure.code, message: failure.message, detail: failure.detail)
    } else if let remote = error as? RemoteError {
      var detail: String?
      if case .unknownMethod(let name) = remote { detail = name }
      if case .invalidArgument(let name) = remote { detail = name }
      self.init(code: remote.code, message: remote.localizedDescription, detail: detail)
    } else {
      let code = String(describing: error).prefix { $0.isLetter || $0.isNumber }
      self.init(code: code.isEmpty ? "failed" : String(code), message: error.localizedDescription)
    }
  }

  init?(_ value: JSONValue?) {
    guard let value, let code = value["code"]?.stringValue else { return nil }
    self.init(
      code: String(code.prefix(64)), message: Text.clean(value["message"]?.stringValue ?? "", limit: 1_000),
      detail: value["detail"]?.stringValue.map { Text.clean($0, limit: 1_000) })
  }

  var json: JSONValue {
    var members: [String: JSONValue] = ["code": .string(code), "message": .string(message)]
    if let detail { members["detail"] = .string(detail) }
    return .object(members)
  }
}
