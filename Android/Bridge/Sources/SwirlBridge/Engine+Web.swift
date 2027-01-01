import CloudStorage
import DownloadKit
import Foundation
import NetworkRoute
import Observation
import TorrentEngine

/// Web downloads, and "what's what?", which decides what a link is for every way of adding one.
///
/// `web.inspect` {url, typed?, quick?, user?, password?, cookies?, headers?} → {kind, alternatives, handler, url, name?, type?, size?, canContinue?,
/// isConfirmed, problem?}; with `quick`, a page of a well-known video site is answered without asking its server, as the add screens do.
/// `web.links` {text} → {count, magnets, first?, names, hidden, last?}: the links in pasted text with numbered series written out, for the
/// add screens' preview, without the whole list. `web.open` {url, as?} or {text}: hands links to whoever takes what they are, the way pasting does; `as` is the
/// kind the person chose instead. `web.add` {urls:[…] or text, …options} → {ids}, where the options are {save?, category?, name?, checksum?,
/// mirrors?:[…], user?, password?, cookies?, headers?:{…}, connections?, speedLimit?, serviceFetches?, paused?, typed?, page?}.
/// `web.addMetalink` {url, names?:[…], …options} → {ids}. `web.pageLinks` {url, user?, password?, cookies?} → {links:[{url, name, text?, kind}],
/// kinds:[…]}. `web.addPage` {url, kinds:[…], …options} → {ids}. `web.pause`, `web.resume`, `web.retry`, `web.startOver`, `web.reveal` {id}.
/// `web.remove` {id, deleteFile?}. `web.removeFinished`, `web.pauseAll`, `web.resumeAll`. `web.move` {id, to}. `web.setSpeedLimit` {id, limit?}.
/// `web.addChecksum` {id, checksum}. `web.setSignIn` {id, user?, password?, cookies?, headers?}. `web.addMirror` {id, url}.
/// `web.replaceLink` {id, url, typed?}: a new address for the file, used only once it shows the same file, and then it goes on.
/// `web.offerPage` {url, typed?, …options} → {offered}: the files a page links to wait to be chosen by kind, in the `web` event's
/// `pageOffer`; false when it links to none. `web.takeOffer` {kinds:[…]} → {ids}. `web.dismissOffer`.
///
/// Events: `web` {downloads:[…], waiting?, hasLoaded, pageOffer?: {page, links:[…], kinds:[…]}}; `webCompleted` {one of the downloads}; `webFailed` {id, name, message};
/// `webNotify` {id, name, action, title, body} and `webAutomation` {id, name, category?, action, automation, path?, results, problems} for what a
/// category does once one is done.
extension Engine {
  /// Android's own addresses, from the networks the route knows, so that no link from elsewhere leads to this device.
  nonisolated static let deviceAddresses: @Sendable () -> [String] = { NetworkRouter.shared.interfaces.flatMap { $0.addresses.map(\.description) } }

  func startWeb() {
    web.onCompletion = { download in Events.send("webCompleted", JSON.webDownload(download)) }
    web.onFailure = { download, message in Events.send("webFailed", ["id": download.id, "name": download.name, "message": message]) }
    // In the form of the categories' `category.notify` and `category.automation`, which Kotlin shows and broadcasts the same way.
    web.onNotify = { [weak self] title, body, id in
      Events.send("webNotify", JSON.object(["id": id, "name": self?.web.download(id)?.name ?? title, "action": "notify", "title": title, "body": body]))
    }
    web.onAutomation = { name, download in
      Events.send(
        "webAutomation",
        JSON.object([
          "id": download.id, "name": download.name, "category": download.note.category, "action": "automation", "automation": name,
          "path": download.fileURL?.path, "results": download.note.results, "problems": download.note.problems,
        ]))
      return true
    }
    web.start()
    watchWeb()
  }

  /// Sends the `web` event now, and again whenever something in it changed, at most a few times a second. A host that lends its
  /// stores keeps their hooks, and only this is watched for the devices it answers.
  func watchWeb() {
    guard !isStopped else { return }
    let state = withObservationTracking { webState } onChange: { [weak self] in
      Task { @MainActor [weak self] in
        try? await Task.sleep(for: .milliseconds(400))
        self?.watchWeb()
      }
    }
    Events.send("web", state)
  }

  private var webState: JSON.Object {
    JSON.object([
      "downloads": web.downloads.map(JSON.webDownload), "waiting": web.waiting.map(JSON.reason), "hasLoaded": web.hasLoaded,
      "pageOffer": web.pageOffer.map { offer in JSON.pageLinks(offer.links).merging(["page": offer.page.absoluteString]) { _, new in new } },
    ])
  }

  func webCall(_ method: String, _ a: Arguments) async throws -> Any? {
    switch method {
    case "web.inspect":
      if a.flag("quick"), let url = WebDownloadStore.address(try a.text("url")), let known = LinkFacts.videoSite(url) { return JSON.linkFacts(known) }
      guard let facts = await web.inspect(try a.text("url"), typedByPerson: a.flag("typed"), signIn: webSignIn(a)) else { throw DownloadError.notWebAddress }
      return JSON.linkFacts(facts)
    case "web.links":
      let batch = LinkBatch(text: try a.text("text"))
      let others = batch.others
      let shown = others.count > 5 ? Array(others.prefix(3)) : others
      return JSON.object([
        "count": others.count, "magnets": batch.magnets.count, "first": (others.first ?? batch.magnets.first)?.absoluteString,
        "names": shown.map(LinkFacts.likelyName(of:)), "hidden": others.count > 5 ? others.count - 4 : 0,
        "last": others.count > 5 ? others.last.map(LinkFacts.likelyName(of:)) : nil,
      ])
    case "web.open":
      let options = try webOptions(a)
      if let text = a.optionalText("text") {
        await web.open(text: text, options: options)
      } else {
        guard let url = WebDownloadStore.address(try a.text("url")) else { throw DownloadError.notWebAddress }
        await web.open(url, as: a.optionalText("as").flatMap(LinkFacts.Kind.init(rawValue:)), options: options)
      }
    case "web.add":
      let links = a.optionalText("text").map { LinkBatch(text: $0) }.map { $0.magnets + $0.others } ?? a.texts("urls").compactMap(WebDownloadStore.address)
      return ["ids": try await web.add(links, options: try webOptions(a))]
    case "web.addMetalink":
      guard let url = WebDownloadStore.address(try a.text("url")) else { throw DownloadError.notWebAddress }
      let names = a.values["names"] == nil ? nil : Set(a.texts("names"))
      return ["ids": try await web.addMetalink(url, options: try webOptions(a), names: names)]
    case "web.pageLinks":
      return JSON.pageLinks(try await web.pageLinks(try a.text("url"), signIn: webSignIn(a), typedByPerson: a.flag("typed")))
    case "web.addPage":
      guard let url = WebDownloadStore.address(try a.text("url")) else { throw DownloadError.notWebAddress }
      let kinds = Set(a.texts("kinds").compactMap(ContentKind.init(rawValue:)))
      guard !kinds.isEmpty else { throw BridgeError.missing("kinds") }
      let page = try await web.pageLinks(url.absoluteString, signIn: webSignIn(a), typedByPerson: a.flag("typed"))
      return ["ids": try await web.add(page: page, from: url, kinds: kinds, options: try webOptions(a))]
    case "web.pause": web.pause(try a.text("id"))
    case "web.resume": web.resume(try a.text("id"))
    case "web.retry": web.retry(try a.text("id"))
    case "web.startOver": web.startOver(try a.text("id"))
    case "web.reveal": web.reveal(id: try a.text("id"))
    case "web.remove": try await web.remove(try a.text("id"), deletingFile: a.flag("deleteFile"))
    case "web.removeFinished": web.removeFinished()
    case "web.pauseAll": web.pauseAll()
    case "web.resumeAll": web.resumeAll()
    case "web.move": web.move(try a.text("id"), to: a.integer("to") ?? 0)
    case "web.setSpeedLimit": web.setSpeedLimit(a.integer("limit"), for: try a.text("id"))
    case "web.addChecksum": try await web.addChecksum(try a.text("checksum"), to: try a.text("id"))
    case "web.setSignIn": web.setSignIn(webSignIn(a), for: try a.text("id"))
    case "web.addMirror": try await web.addMirror(try a.text("url"), to: try a.text("id"))
    case "web.replaceLink": try await web.replaceLink(try a.text("url"), of: try a.text("id"), typedByPerson: a.flag("typed"))
    case "web.offerPage": return ["offered": try await web.offerPage(try a.text("url"), options: try webOptions(a))]
    case "web.takeOffer":
      let kinds = Set(a.texts("kinds").compactMap(ContentKind.init(rawValue:)))
      guard !kinds.isEmpty else { throw BridgeError.missing("kinds") }
      return ["ids": try await web.takeOffer(kinds: kinds)]
    case "web.dismissOffer": web.dismissOffer()
    default: throw BridgeError.unknownMethod(method)
    }
    return nil
  }

  /// What Kotlin's add sheet chose.
  private func webOptions(_ a: Arguments) throws -> WebDownloadOptions {
    var options = WebDownloadOptions()
    options.location = try a.place()
    options.category = a.optionalText("category")
    options.name = a.optionalText("name")
    options.checksum = a.optionalText("checksum")
    options.mirrors = a.texts("mirrors")
    options.signIn = webSignIn(a)
    options.connections = a.integer("connections")
    options.speedLimit = a.integer("speedLimit")
    options.letsServiceFetch = a.flag("serviceFetches")
    options.startsPaused = a.values["paused"] == nil ? nil : a.flag("paused")
    options.typedByPerson = a.flag("typed")
    options.page = a.optionalText("page").flatMap(WebDownloadStore.address)
    return options
  }

  private func webSignIn(_ a: Arguments) -> DownloadSignIn? {
    let headers = (a.values["headers"] as? [String: Any])?.compactMapValues { $0 as? String } ?? [:]
    let signIn = DownloadSignIn(user: a.optionalText("user"), password: a.optionalText("password"), cookies: a.optionalText("cookies"), headers: headers)
    return signIn.isEmpty ? nil : signIn
  }
}

extension JSON {
  /// One web download, as Kotlin's `WebDownload` reads it.
  static func webDownload(_ download: WebDownload) -> Object {
    let status = download.status
    var asksForSignIn = false
    switch status.error {
    case .needsSignIn?, .signInRefused?: asksForSignIn = true
    default: break
    }
    return object([
      "id": download.id, "url": status.url.absoluteString, "name": status.name, "state": status.state.rawValue, "size": status.size,
      "received": status.received, "speed": status.speed, "timeLeft": status.timeLeft, "progress": status.progress,
      "connections": status.connections.count, "transport": status.connections.compactMap(\.transport).first,
      "lanes": status.connections.map { object(["host": $0.host, "speed": $0.speed, "position": $0.position, "end": $0.end, "transport": $0.transport]) },
      "sources": status.sources.map {
        object([
          "host": $0.host, "state": $0.state.rawValue, "connections": $0.connections, "speed": $0.speed, "received": $0.received, "errors": $0.errors,
          "problem": $0.problem?.errorDescription, "etag": $0.validator?.etag, "lastModified": $0.validator?.lastModified?.timeIntervalSince1970,
        ])
      },
      "checked": status.checked, "canContinue": status.canContinue, "path": download.note.cloud == nil ? status.file?.path : nil, "place": status.place,
      "cloud": download.cloudLocation.map { encode($0) }, "type": status.type, "check": status.check.result.rawValue, "checkMessage": status.check.message, "checkLine": status.check.line,
      "warnings": status.warnings.map(\.message), "error": status.message, "asksForSignIn": asksForSignIn, "reason": download.reason,
      "added": status.added.timeIntervalSince1970, "finished": status.finished?.timeIntervalSince1970, "position": status.queuePosition,
      "category": download.note.category, "hasSignIn": download.note.hasSignIn, "isHeld": download.note.isHeld,
      "serviceFetches": download.note.letsServiceFetch, "speedLimit": status.speedLimit, "results": download.note.results, "problems": download.note.problems,
    ])
  }

  /// What `inspect` found out about a link.
  static func linkFacts(_ facts: LinkFacts) -> Object {
    object([
      "kind": facts.kind.rawValue, "alternatives": facts.alternatives.map(\.rawValue), "handler": facts.kind.handler.rawValue, "url": facts.url.absoluteString,
      "name": facts.name, "type": facts.type, "size": facts.size, "canContinue": facts.canContinue, "isConfirmed": facts.isConfirmed,
      "problem": facts.problem?.errorDescription,
    ])
  }

  /// The files a page links to, the kinds with most first.
  static func pageLinks(_ page: PageLinks) -> Object {
    [
      "links": page.links.map { object(["url": $0.url.absoluteString, "name": $0.name, "text": $0.text, "kind": $0.kind.rawValue]) },
      "kinds": page.kinds.map(\.rawValue),
    ]
  }
}
