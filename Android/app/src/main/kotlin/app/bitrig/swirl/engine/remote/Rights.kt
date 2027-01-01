package app.bitrig.swirl.engine.remote

import kotlinx.serialization.json.JsonElement
import kotlinx.serialization.json.JsonNull
import kotlinx.serialization.json.JsonObject
import kotlinx.serialization.json.JsonPrimitive
import kotlinx.serialization.json.booleanOrNull
import kotlinx.serialization.json.doubleOrNull

/**
 * Which of the bridge's methods a server takes from afar, and the right each one needs: the table of RemoteKit's Rights.swift
 * (`RemoteMethods.all`), so that the app can say why something isn't possible before it asks. The server decides in the end, and its
 * welcome lists what this device may call there.
 */
object RemoteRights {
  private val table: Map<String, RemoteRight> = buildMap {
    fun allow(right: RemoteRight, vararg names: String) = names.forEach { put(it, right) }
    allow(RemoteRight.look, "settings.get", "torrent.details", "cloud.accounts", "remote.leave")
    allow(RemoteRight.look, "feed.rule.list", "feed.rule.preview", "feed.rule.checkPattern", "feed.rule.history", "feed.rule.export", "feed.opml.export")
    allow(RemoteRight.add, "torrent.inspect", "torrent.add", "torrent.addMagnet", "media.add", "feed.download", "media.info", "media.cancelLookups")
    // As RemoteKit: what seeding from the cloud would read there is only counted, and the temporary space for the files that are chosen
    // is part of adding a torrent that was looked at.
    allow(RemoteRight.look, "cloudSeeding.estimate")
    allow(RemoteRight.add, "torrent.space")
    allow(
      RemoteRight.control, "torrent.resume", "torrent.pause", "torrent.stop", "torrent.forceStart", "torrent.recheck", "torrent.reannounce", "torrent.resumeAll",
      "torrent.pauseAll", "torrent.setLabels", "torrent.setPriority", "torrent.setSequential", "torrent.setLimits", "torrent.setSeedingGoals",
      "torrent.setFilePriorities", "torrent.rename", "torrent.renameFile", "torrent.moveInQueue", "torrent.addTracker", "torrent.removeTracker", "torrent.addPeer",
      "torrent.streamURL", "torrent.move", "torrent.remove", "media.pause", "media.resume", "media.retry", "media.removeFinished", "media.playURL", "media.remove",
      "feed.refresh", "feed.refreshAll", "feed.refreshDue", "feed.markRead", "feed.markAllRead", "cloud.list", "cloud.playURL", "cloud.stopPlaying",
      "cloud.retryUpload", "cloud.cancelUpload",
    )
    // As RemoteKit: comparing a file that arrived in the server's cloud reads it back, as playing does, and clearing the list leaves the files.
    allow(RemoteRight.control, "uploads.compare", "uploads.clear")
    // As RemoteKit: a transfer's checks, super-seeding and web seeds; adding a web seed names an address, which needs manage.
    allow(
      RemoteRight.control, "check.pause", "check.resume", "torrent.setSuperSeeding", "torrent.removeWebSeed", "torrent.setWebSeedEnabled",
      "torrent.setWebSeedsEnabled",
    )
    allow(RemoteRight.manage, "torrent.addWebSeed")
    // As RemoteKit: the server's own cloud connections, browsed with control and changed with manage.
    allow(RemoteRight.control, "cloud.capabilities", "cloud.space", "cloud.search")
    allow(RemoteRight.manage, "cloud.rename", "cloud.move", "cloud.copy", "cloud.share")
    allow(
      RemoteRight.manage, "settings.set", "torrent.create", "cloud.upload", "feed.add", "feed.remove", "feed.setFilter", "cloud.connect", "cloud.remove",
      "cloud.createFolder", "cloud.delete", "remote.devices", "remote.removeDevice", "remote.setRights", "remote.invite", "feed.rule.save",
      "feed.opml.import",
      "feed.rule.remove", "feed.rule.setEnabled", "feed.rule.move", "feed.rule.clearHistory", "feed.rule.resetEpisodes", "feed.login.set", "feed.login.remove",
      "feed.setInterval",
    )
    // Categories: previews are only looked at, putting transfers into one is controlling them, and the categories themselves
    // with their rules and folders are the server's settings.
    allow(RemoteRight.look, "category.list", "category.preview", "category.previewName", "category.suggest")
    allow(
      RemoteRight.control, "category.assign", "category.change", "category.moveTransfers", "category.relabel", "category.undo", "category.cancel",
      "category.dismiss",
    )
    allow(
      RemoteRight.manage, "category.add", "category.save", "category.remove", "category.reorder", "category.saveRule", "category.removeRule",
      "category.reorderRule", "category.setFallback", "category.setSkip", "category.replace",
    )
    // Unfinished uploads at the services and folders kept in step, and reading what a playing method opened there.
    allow(RemoteRight.control, "unfinished.remember", "unfinished.look", "sync.preview", "sync.run", "sync.cancel", "stream.read", "stream.close")
    // As RemoteKit: what the server converts to while it plays, which needs what playing needs.
    allow(RemoteRight.control, "stream.conversions")
    allow(RemoteRight.manage, "unfinished.remove", "unfinished.removeSwirls", "sync.add", "sync.update", "sync.remove")
    // Web downloads: looking at links and adding are adding, going on, the queue and limits of one that's there controlling, and
    // removing one or starting over managing, since one that isn't finished takes what it loaded with it.
    allow(RemoteRight.add, "web.add", "web.addMetalink", "web.addPage", "web.inspect", "web.pageLinks", "web.links")
    allow(
      RemoteRight.control, "web.pause", "web.resume", "web.retry", "web.pauseAll", "web.resumeAll", "web.move", "web.setSpeedLimit", "web.addChecksum",
      "web.setSignIn", "web.addMirror", "web.replaceLink",
    )
    allow(RemoteRight.manage, "web.remove", "web.removeFinished", "web.startOver")
    // As RemoteKit, the server's own pages: what they show is looked at; banning a transfer's peer and loading the lists or the extra
    // trackers again are controlling; the rest is the server's settings, its counts, its route and its backups, which need manage.
    allow(RemoteRight.look, "queue.timeline", "history.get", "ban.list", "trackers.extraList", "backup.state", "backup.health", "diagnostics.report")
    allow(RemoteRight.control, "ban.add", "blocklist.update", "trackers.updateExtraList")
    allow(
      RemoteRight.manage, "route.setProxy", "route.useInterface", "route.pickVPN", "route.addException", "route.test", "route.stopTest", "blocklist.add",
      "blocklist.import", "blocklist.remove", "blocklist.setEnabled", "ban.lift", "ban.liftAll", "trackers.replace", "history.delete", "mobileData.reset",
      "portMapping.retry", "reachability.check",
    )
    allow(
      RemoteRight.manage, "backup.create", "backup.open", "backup.restore", "backup.close", "backup.cancel", "backup.makeCopy", "backup.setPassword",
      "backup.export", "backup.repair", "import.detect", "import.scan", "import.preview", "import.makeCategories", "import.run", "import.close",
    )
  }

  /**
   * Arguments that need `manage` when they're anything but a plain no, such as deleting a transfer's data with it. An address typed for the
   * server (`typed`) may lead into the server's own network, which only a device that manages may have it visit.
   */
  private val destructive = mapOf(
    "torrent.remove" to listOf("deleteData", "deleteFiles"), "media.remove" to listOf("deleteFile"), "sync.run" to listOf("confirmed"),
    "web.add" to listOf("typed"), "web.addMetalink" to listOf("typed"), "web.addPage" to listOf("typed"), "web.inspect" to listOf("typed"),
    "web.pageLinks" to listOf("typed"), "web.replaceLink" to listOf("typed"),
    // Another address for the extra trackers is one for the server to visit.
    "trackers.updateExtraList" to listOf("address"),
  )

  /** The families of methods that go to a chosen server, because they act on what the screens show of it. Everything else is about this phone. */
  private val served = listOf(
    "torrent.", "media.", "feed.", "cloud.", "remote.", "settings.", "check.", "uploads.", "cloudSeeding.", "category.", "unfinished.", "sync.", "stream.",
    "web.", "queue.", "history.", "mobileData.", "route.", "ban.", "blocklist.", "trackers.", "backup.", "import.", "diagnostics.", "portMapping.",
    "reachability.",
  )

  /**
   * Methods of those families that always act on this phone, also while a server is shown, since they're about the phone itself: the networks
   * Android reports and the relay for Kotlin's own connections, which follow this phone's route, and the app's own choices that this phone's
   * backups take along. Servers never take them from afar. Its conditions and watched folders (`conditions.`, `watch.`) aren't served at all.
   */
  private val ownMethods = setOf("route.networks", "route.relay", "backup.platform")

  /** Methods of those families that only make sense on this phone, with why. */
  enum class HereOnly { files, serverFile }

  fun hereOnly(method: String): HereOnly? = when {
    // They hand over this phone's own files.
    method == "media.share" || method == "media.unshare" -> HereOnly.files
    // A server's file is on the server, which shows it on its own screen only.
    method == "web.reveal" -> HereOnly.serverFile
    else -> null
  }

  fun isServed(method: String) = served.any { method.startsWith(it) } && hereOnly(method) == null && method !in ownMethods

  /** What a call needs there, or null for one that servers don't take from afar at all. */
  fun needs(method: String, arguments: JsonObject): RemoteRight? {
    val right = table[method] ?: return null
    val isDestructive = destructive[method].orEmpty().any { name -> isYes(arguments[name]) }
    return if (isDestructive) RemoteRight.manage else right
  }

  /** Anything but a plain no counts as yes, as on the server: the engine reads numbers, and numbers in text, as flags. */
  private fun isYes(value: JsonElement?): Boolean = when (value) {
    null, JsonNull -> false
    // A number that is zero in any spelling, such as 0.0 or -0, is a no, as RemoteKit reads it.
    is JsonPrimitive -> value.isString || !(value.booleanOrNull == false || value.doubleOrNull == 0.0)
    else -> true
  }
}
