#if canImport(Darwin)
import Darwin
#elseif canImport(Android)
import Android
#elseif canImport(Glibc)
import Glibc
#endif
import Foundation

/// What a paired device may do. Each one includes the ones before it.
public enum RemoteRight: String, Sendable, Hashable, Codable, CaseIterable, Comparable {
  /// See transfers, downloads, feeds, the cloud's accounts and the settings.
  case look
  /// Also add torrents, magnet links, feed items and video or audio from websites.
  case add
  /// Also pause, resume, remove from the list, prioritize, rename, move between allowed folders, browse the cloud and play.
  case control
  /// Also change settings, feeds and cloud accounts, delete data and files, create torrents, and manage the paired devices.
  case manage

  private var rank: Int {
    switch self {
    case .look: 0
    case .add: 1
    case .control: 2
    case .manage: 3
    }
  }

  public static func < (lhs: RemoteRight, rhs: RemoteRight) -> Bool { lhs.rank < rhs.rank }
}

/// The rule for one method of the bridge's language (Docs/MOBILE.md) when it comes from another device.
public struct RemoteMethod: Sendable, Hashable {
  /// What it needs at least.
  public let right: RemoteRight
  /// Arguments that need `manage` when they're true, such as deleting a transfer's data with it.
  public let destructive: [String]
  /// The arguments that name files or folders on the server, as paths of member names ("*" for every item of a list). Each
  /// one has to be inside an allowed folder.
  public let paths: [[String]]
  /// It names addresses for the server to visit: a video's page, a torrent's trackers and the peers of a link, a tracker or a
  /// peer. A device that doesn't manage can't have the server visit this device or its own network, so such a call gets
  /// `internetOnly` (`limited(_:for:)`), which the engine holds to after redirects and name lookups too.
  public let visits: Bool

  /// What a call with these arguments needs. Anything but a plain no counts as yes, since the engine also reads numbers, and
  /// numbers in text, as flags.
  public func needs(_ arguments: JSONValue) -> RemoteRight {
    let isDestructive = destructive.contains { name in
      switch arguments[name] {
      case nil, .null?, .bool(false)?, .integer(0)?: false
      default: true
      }
    }
    return isDestructive ? .manage : right
  }

  /// The arguments as the engine gets them from a device with these rights: for one that doesn't manage, a call that names
  /// addresses says `internetOnly`, whatever the device sent.
  public func limited(_ arguments: JSONValue, for rights: RemoteRight) -> JSONValue {
    guard visits, rights < .manage, case .object(var members) = arguments else { return arguments }
    members[RemoteMethods.internetOnly] = .bool(true)
    return .object(members)
  }
}

/// Which methods other devices may call, and what each one needs. Anything that isn't listed is refused, so a method that's
/// new in the bridge only becomes reachable from afar once it's here.
public enum RemoteMethods {
  /// The bridge's argument for addresses that may only be on the internet: not this device, its local network, or anything
  /// a name or a redirect leads to there (Docs/REMOTE.md, "Rights").
  public static let internetOnly = "internetOnly"

  public static let all: [String: RemoteMethod] = {
    var table: [String: RemoteMethod] = [:]
    func allow(_ right: RemoteRight, _ names: [String], paths: [[String]] = [], destructive: [String] = [], visits: Bool = false) {
      for name in names { table[name] = RemoteMethod(right: right, destructive: destructive, paths: paths, visits: visits) }
    }
    let save = [["save", "folder"]]

    allow(.look, ["settings.get", "torrent.details", "cloud.accounts", "remote.leave"])
    // The categories that a transfer added from afar can go into, with their names.
    allow(.look, ["category.list"])
    // What seeding from the cloud would read from the services, which the page that turns it on says first. It only counts what
    // the transfers and the settings show, and reads nothing.
    allow(.look, ["cloudSeeding.estimate"])
    // Reading what a playing method opened (Streams.swift), which needs the right to play in the first place.
    allow(.control, Array(RemoteStreams.methods))
    // What the server converts to while it plays (Converting.swift). Converting is playing: the playing methods' `convert` and
    // `start` need nothing more than they do, and the server's limit on conversions holds for every device alike.
    allow(.control, [RemoteConversionRequest.offers])

    allow(.add, ["torrent.inspect"], paths: [["path"]])
    // The temporary space that a torrent which was looked at needs on the server on its way to the cloud, for the files that are
    // chosen. It names no file, only the token that torrent.inspect gave.
    allow(.add, ["torrent.space"])
    // A torrent's trackers, a link's trackers and peers, and a video's page are addresses for the server to visit. What a feed
    // links to is the feed's, which a device that manages added, and which its rules would download as well.
    allow(.add, ["torrent.add", "torrent.addMagnet", "media.add"], paths: save, visits: true)
    allow(.add, ["feed.download"], paths: save)
    allow(.add, ["media.info"], visits: true)
    allow(.add, ["media.cancelLookups"])
    allow(.control, ["torrent.addTracker", "torrent.addPeer"], visits: true)

    allow(
      .control,
      [
        "torrent.resume", "torrent.pause", "torrent.stop", "torrent.forceStart", "torrent.recheck", "torrent.reannounce", "torrent.resumeAll",
        "torrent.pauseAll", "torrent.setLabels", "torrent.setPriority", "torrent.setSequential", "torrent.setLimits", "torrent.setSeedingGoals",
        "torrent.setFilePriorities", "torrent.rename", "torrent.renameFile", "torrent.moveInQueue", "torrent.removeTracker",
        "torrent.streamURL", "media.pause", "media.resume", "media.retry", "media.removeFinished", "media.playURL", "feed.refresh",
        "feed.refreshAll", "feed.markRead", "feed.markAllRead", "cloud.list", "cloud.playURL", "cloud.stopPlaying", "cloud.retryUpload",
        "cloud.cancelUpload",
      ])
    // The files that arrived in the server's cloud: comparing one reads it back from the service, as playing it does, and
    // clearing the list forgets them where they are, as removing finished downloads from the list does.
    allow(.control, ["uploads.compare", "uploads.clear"])
    // A transfer's checks, super-seeding and web seeds, as its details offer them. Adding a web seed names an address for the
    // server to visit, so it needs as much as typing one does (web.add).
    allow(
      .control,
      ["check.pause", "check.resume", "torrent.setSuperSeeding", "torrent.removeWebSeed", "torrent.setWebSeedEnabled", "torrent.setWebSeedsEnabled"])
    allow(.manage, ["torrent.addWebSeed"])
    // The server's own cloud connections, as browsing them does (cloud.list); changing what's in them is the person's, as
    // creating folders and deleting is.
    allow(.control, ["cloud.capabilities", "cloud.space", "cloud.search"])
    allow(.manage, ["cloud.rename", "cloud.move", "cloud.copy", "cloud.share"])
    allow(.control, ["torrent.move"], paths: [["folder"]])
    allow(.control, ["torrent.remove"], destructive: ["deleteData", "deleteFiles"])
    allow(.control, ["media.remove"], destructive: ["deleteFile"])

    // Every setting that names a folder: the categories' places, unfinished folders and where they unpack, the watched folders
    // and where they move what they added, the unfinished folder and the backups.
    allow(
      .manage, ["settings.set"],
      paths: [
        ["downloadFolderPath"], ["backupFolderPath"], ["disk", "unfinishedFolder"], ["categories", "categories", "*", "place", "folder"],
        ["categories", "categories", "*", "unfinishedFolder"], ["categories", "categories", "*", "afterwards", "unpack", "folder"],
        ["watchedFolders", "folders", "*", "path"], ["watchedFolders", "folders", "*", "moveTo", "path"],
      ])
    allow(.manage, ["torrent.create"], paths: [["path"], ["output"]])
    allow(.manage, ["cloud.upload"], paths: [["files", "*"]])
    allow(
      .manage,
      [
        "feed.add", "feed.remove", "feed.setFilter", "cloud.connect", "cloud.remove", "cloud.createFolder", "cloud.delete",
        "remote.devices", "remote.removeDevice", "remote.setRights",
      ])
    // An invitation for a browser to Swirl Server's web page, which its host answers (Docs/REMOTE.md, "Signing in").
    allow(.manage, ["remote.invite"])
    allow(.look, ["feed.rule.list", "feed.rule.preview", "feed.rule.checkPattern", "feed.rule.history", "feed.rule.export", "feed.opml.export"])
    allow(.control, ["feed.refreshDue"])
    allow(.manage, ["feed.rule.save"], paths: [["rule", "action", "place", "folder"]])
    allow(.manage, ["feed.opml.import"], paths: [["path"]])
    allow(
      .manage,
      [
        "feed.rule.remove", "feed.rule.setEnabled", "feed.rule.move", "feed.rule.clearHistory", "feed.rule.resetEpisodes", "feed.login.set",
        "feed.login.remove", "feed.setInterval",
      ])
    // Categories: what rules would do is only looked at; putting transfers into one is controlling them; the categories,
    // their rules and their folders are the server's settings.
    let categoryFolders = [["place", "folder"], ["unfinishedFolder"], ["afterwards", "unpack", "folder"]]
    allow(.look, ["category.preview", "category.previewName", "category.suggest"])
    allow(.control, ["category.assign", "category.relabel", "category.undo", "category.cancel", "category.dismiss"])
    allow(.control, ["category.change"], paths: [["change", "folder"]])
    allow(.control, ["category.moveTransfers"], paths: [["folder"]])
    allow(
      .manage, ["category.add", "category.remove", "category.reorder", "category.saveRule", "category.removeRule", "category.reorderRule", "category.setFallback",
        "category.setSkip"])
    allow(.manage, ["category.save"], paths: categoryFolders.map { ["category"] + $0 })
    allow(.manage, ["category.replace"], paths: categoryFolders.map { ["settings", "categories", "*"] + $0 })
    // Unfinished uploads at the services: looking asks the service, removing deletes what it kept. Opening the list
    // (`unfinished.review`, `unfinished.close`) is the server's own screen, which another device has no business opening.
    allow(.control, ["unfinished.remember", "unfinished.look"])
    allow(.manage, ["unfinished.remove", "unfinished.removeSwirls"])
    // Folders kept in step: a sync that only copies what's new is like trying an upload again; replacing and deleting,
    // and changing what a pair does, are managing.
    allow(.control, ["sync.preview", "sync.cancel"])
    allow(.control, ["sync.run"], destructive: ["confirmed"])
    allow(.manage, ["sync.update", "sync.remove"])
    allow(.manage, ["sync.add"], paths: [["folder"]])
    // Web downloads: looking at a link, reading a page's links and adding are adding; going on, the queue, limits, checksums,
    // mirrors and sign-ins of one that's there are controlling. Removing one needs `manage`, since one that isn't finished always
    // takes what it loaded with it, and so does starting over. An address on the server or in its own network (`typed`) needs
    // `manage` too: a device that may only add or control can't have the server visit its network, or its cloud's, for it.
    allow(.add, ["web.add", "web.addMetalink", "web.addPage"], paths: save, destructive: ["typed"])
    allow(.add, ["web.inspect", "web.pageLinks"], destructive: ["typed"])
    allow(.add, ["web.links"])
    allow(
      .control,
      ["web.pause", "web.resume", "web.retry", "web.pauseAll", "web.resumeAll", "web.move", "web.setSpeedLimit", "web.addChecksum", "web.setSignIn", "web.addMirror"])
    // A new address for a download's file is controlling it, and one typed for the server's own network needs `manage`, as above.
    allow(.control, ["web.replaceLink"], destructive: ["typed"])
    allow(.manage, ["web.remove", "web.removeFinished", "web.startOver"])
    // The server's own pages. What they show is looked at: what the time plans do over a week, the history of what moved,
    // the bans (peers' addresses, which a transfer's details show too), the extra trackers' list, the backups, whether the
    // library is whole, and the diagnostics report, which describes the server and comes back without addresses (FromAfar.swift).
    allow(.look, ["queue.timeline", "history.get", "ban.list", "trackers.extraList", "backup.state", "backup.health", "diagnostics.report"])
    // A transfer's details offer banning one of its peers, and loading the lists or the extra trackers again is like refreshing a
    // feed. Another address for the extra trackers is one for the server to visit, which needs as much as typing one does.
    allow(.control, ["ban.add", "blocklist.update"])
    allow(.control, ["trackers.updateExtraList"], destructive: ["address"])
    // The rest is the server's settings: the time plans with their conditions (`queue`) and the watched folders go by settings.set;
    // the route with its interface, VPN, exceptions and Test, and the proxy's password, which goes into the server's encrypted
    // store and never comes back; the lists, the bans and every transfer's trackers; the counts it keeps; and asking the router
    // or the check from outside, which act for its own connection.
    allow(
      .manage,
      [
        "route.setProxy", "route.useInterface", "route.pickVPN", "route.addException", "route.test", "route.stopTest", "blocklist.add",
        "blocklist.remove", "blocklist.setEnabled", "ban.lift", "ban.liftAll", "trackers.replace", "history.delete", "mobileData.reset",
        "portMapping.retry", "reachability.check",
      ])
    allow(.manage, ["blocklist.import"], paths: [["path"]])
    // Backups stay on the server. A new one goes into an allowed folder, encrypted with the password the person gives
    // (FromAfar.swift); an automatic copy goes where the server keeps them, as it would by itself. Opening one is the first step of
    // restoring, which replaces the library: a file in an allowed folder, or an automatic copy by its name (`copy`). What a restore
    // or an import brings back stays inside the allowed folders, whatever the backup or the other app names (`confined`).
    allow(.manage, ["backup.create", "backup.open"], paths: [["path"]])
    allow(.manage, ["backup.restore", "import.preview", "import.run"], paths: [["folders", "*", "to"], ["fallbackFolder"]])
    allow(.manage, ["backup.close", "backup.cancel", "backup.makeCopy", "backup.setPassword", "import.makeCategories", "import.close"])
    allow(.manage, ["backup.export"], paths: [["folder"]])
    allow(.manage, ["backup.repair"], paths: [["torrentFolders", "*"], ["dataFolders", "*"]])
    allow(.manage, ["import.detect", "import.scan"], paths: [["folder"]])
    // Nor conditions.report, route.networks and the watch. methods, which are what Android measures and reads of its own device;
    // route.relay, which hands out the password of this device's own relay; history.export, which answers with a file in the
    // server's cache, while a device makes the same file from history.get (`HistoryEntry.file`); or backup.platform, the app's own.
    // Nor feed.rule.import: a file of rules can name folders that aren't allowed.
    // Nor web.reveal, which shows a file on the server's own screen, or web.open and a page's offer (web.offerPage, web.takeOffer,
    // web.dismissOffer), which open its screens: a device reads a page's links itself (web.pageLinks) and adds them (web.addPage).
    // Never from afar: app.samples and app.network describe this device, and media.share and media.unshare work on its files.
    // Nor app.memoryPressure, app.memoryUsage and app.cameToFront, which are what this device's system tells the app of its memory
    // and its screen; the pairingCode. methods, this device's own pairing with a server, whose secret never leaves it; the ssh.
    // methods, its own signing in to SFTP servers, with the person's answers and the keys and signatures of its Keystore; or
    // torrent.file, whose file holds the trackers' logins, which are the person's.
    return table
  }()

  /// The methods that RemoteKit answers itself, about the paired devices.
  static let ownPrefix = "remote."
  /// Those of them that the host answers, since only some hosts have them: offered where `Configuration.methods` names them.
  static let hosted: Set<String> = ["remote.invite"]
}

/// The folders on the server that other devices may name. Files elsewhere can't be read, written or chosen from afar.
public struct FolderRule: Sendable, Hashable {
  /// The allowed folders, as the system sees them, with their links followed.
  public let roots: [String]

  public init(_ folders: [String]) { roots = folders.compactMap(Self.resolve) }

  /// The path as the server should use it, or nil when it's outside every allowed folder.
  public func allows(_ path: String) -> String? {
    guard let resolved = Self.resolve(path) else { return nil }
    return roots.contains { $0 == "/" || resolved == $0 || resolved.hasPrefix($0 + "/") } ? resolved : nil
  }

  /// Checks every path of a call's arguments, and gives them back with each path as it was checked.
  func check(_ arguments: JSONValue, _ paths: [[String]]) -> JSONValue? {
    var result = arguments
    for path in paths {
      guard let checked = check(result, path[...]) else { return nil }
      result = checked
    }
    return result
  }

  private func check(_ value: JSONValue, _ path: ArraySlice<String>) -> JSONValue? {
    guard let first = path.first else {
      // A path that isn't text is no path, and is left to the method to refuse.
      guard case .string(let text) = value else { return value }
      return allows(text).map { JSONValue.string($0) }
    }
    if first == "*" {
      guard case .array(let items) = value else { return value }
      var checked: [JSONValue] = []
      for item in items {
        guard let item = check(item, path.dropFirst()) else { return nil }
        checked.append(item)
      }
      return .array(checked)
    }
    guard case .object(var members) = value, let member = members[first] else { return value }
    guard let checked = check(member, path.dropFirst()) else { return nil }
    members[first] = checked
    return .object(members)
  }

  /// The absolute path without ".", ".." and links, or nil for one that can't be a path on the server.
  static func resolve(_ path: String) -> String? {
    guard path.hasPrefix("/"), path.utf8.count <= 4_096, !path.utf8.contains(0) else { return nil }
    var parts: [String] = []
    for part in path.split(separator: "/") {
      if part == "." { continue }
      if part == ".." {
        guard !parts.isEmpty else { return nil }
        parts.removeLast()
        continue
      }
      parts.append(String(part))
    }
    // The longest beginning that exists, with its links followed, and the rest as it was given.
    var count = parts.count
    while count >= 0 {
      let existing = "/" + parts[..<count].joined(separator: "/")
      if let real = realPath(existing) {
        let rest = parts[count...]
        guard let next = rest.first else { return real }
        // A link that leads nowhere would make the new file appear wherever it points.
        let base = real == "/" ? "" : real
        if (try? FileManager.default.destinationOfSymbolicLink(atPath: base + "/" + next)) != nil { return nil }
        return base + "/" + rest.joined(separator: "/")
      }
      count -= 1
    }
    return nil
  }

  private static func realPath(_ path: String) -> String? {
    guard let resolved = realpath(path, nil) else { return nil }
    defer { free(resolved) }
    return String(cString: resolved)
  }
}
