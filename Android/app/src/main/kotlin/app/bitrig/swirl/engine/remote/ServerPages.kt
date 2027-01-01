package app.bitrig.swirl.engine.remote

import app.bitrig.swirl.engine.BackupCopy
import app.bitrig.swirl.engine.BackupState
import app.bitrig.swirl.engine.BackupWork
import app.bitrig.swirl.engine.EngineClient
import app.bitrig.swirl.engine.RouteInterface
import app.bitrig.swirl.engine.RouteLine
import app.bitrig.swirl.engine.RouteReport
import app.bitrig.swirl.engine.RouteRules
import app.bitrig.swirl.engine.RouteState
import app.bitrig.swirl.engine.RouteWay
import app.bitrig.swirl.engine.TrafficGroup
import app.bitrig.swirl.engine.TrafficName
import app.bitrig.swirl.engine.WatchAside
import app.bitrig.swirl.engine.WatchState
import app.bitrig.swirl.engine.WatchStatus
import app.bitrig.swirl.engine.WatchedFolderSettings
import kotlinx.serialization.json.JsonArray
import kotlinx.serialization.json.JsonElement
import kotlinx.serialization.json.JsonObject
import kotlinx.serialization.json.JsonPrimitive
import kotlinx.serialization.json.booleanOrNull
import kotlinx.serialization.json.doubleOrNull
import kotlinx.serialization.json.longOrNull

/** The route of the server that's shown: what it chose, which its settings keep, and what each kind of its traffic may do now. */
data class ServerRoute(val rules: RouteRules = RouteRules(), val state: RouteState = RouteState())

/**
 * A server's `route`, `backups` and `watchedFolders` states, read strictly before its pages show them, as RemoteModel's ServerStates.swift
 * reads the other states: lists cut to what the engine makes at most, texts cleaned and cut, numbers in their range, and members of the wrong
 * kind left out. A value that isn't an object at all is null, and the page keeps what it had. Nothing in them is this phone's, so a network
 * handle of the server's never comes along: this phone's sockets are only ever bound to its own.
 */
object ServerPages {
  private const val NAME = 200
  private const val LINE = 1_000
  private const val PATH = 4_096
  private const val GROUPS = 16
  private const val KINDS = 64
  private const val NETWORKS = 32
  private const val COPIES = 50
  private const val LISTED = 50
  private const val MOST_COUNT = 1_000_000_000L
  /** Seconds since 1970, a long way into the future. */
  private const val MOST_SECONDS = 1.0e11
  private val WAYS = setOf("direct", "interface", "proxy", "off", "waiting")
  private val WORK = setOf("backup", "automatic", "opening", "restore", "scan", "importing", "export", "repair")

  private fun JsonObject.words(key: String, limit: Int = LINE): String? =
    (this[key] as? JsonPrimitive)?.takeIf { it.isString }?.content?.let { Text.clean(it, limit) }?.ifEmpty { null }

  private fun JsonObject.flag(key: String): Boolean = (this[key] as? JsonPrimitive)?.takeIf { !it.isString }?.booleanOrNull ?: false

  private fun JsonObject.whole(key: String, range: LongRange): Long? = (this[key] as? JsonPrimitive)?.takeIf { !it.isString }?.longOrNull?.takeIf { it in range }

  private fun JsonObject.seconds(key: String): Double? =
    (this[key] as? JsonPrimitive)?.takeIf { !it.isString }?.doubleOrNull?.takeIf { it.isFinite() && it in 0.0..MOST_SECONDS }

  private fun JsonObject.objects(key: String, limit: Int): List<JsonObject> = (this[key] as? JsonArray).orEmpty().asSequence().mapNotNull { it as? JsonObject }.take(limit).toList()

  private fun JsonObject.texts(key: String, count: Int, limit: Int): List<String> =
    (this[key] as? JsonArray).orEmpty().asSequence().mapNotNull { (it as? JsonPrimitive)?.takeIf { item -> item.isString }?.content?.let { text -> Text.clean(text, limit) }?.ifEmpty { null } }
      .take(count).toList()

  /** The `route` state: the way of each kind, what waits, the VPN, the interfaces, whether the proxy's password is saved, and the Test. */
  fun route(value: JsonElement?): RouteState? {
    val m = value as? JsonObject ?: return null
    fun network(item: JsonObject): RouteInterface? {
      val name = item.words("name", NAME) ?: return null
      return RouteInterface(name, item.words("title", NAME) ?: name, item.flag("isVPN"), network = null)
    }
    val ways = (m["ways"] as? JsonObject).orEmpty().entries.asSequence().take(KINDS).mapNotNull { (kind, item) ->
      val way = item as? JsonObject ?: return@mapNotNull null
      val id = Text.clean(kind, NAME).ifEmpty { return@mapNotNull null }
      id to RouteWay(way = way.words("way", NAME)?.takeIf { it in WAYS } ?: "waiting", interfaceName = way.words("interface", NAME), network = null, message = way.words("message"))
    }.toMap()
    val lines = m.objects("lines", GROUPS).mapNotNull { line ->
      val group = line.words("group", NAME) ?: return@mapNotNull null
      RouteLine(group, line.words("name", NAME).orEmpty(), line.words("summary").orEmpty(), line.flag("isWaiting"), line.flag("isOff"))
    }
    val groups = m.objects("groups", GROUPS).mapNotNull { group ->
      val id = group.words("id", NAME) ?: return@mapNotNull null
      TrafficGroup(id, group.words("name", NAME).orEmpty(), group.objects("kinds", KINDS).mapNotNull { kind -> kind.words("id", NAME)?.let { TrafficName(it, kind.words("name", NAME).orEmpty()) } })
    }
    val report = (m["report"] as? JsonObject)?.let { test ->
      RouteReport(test.words("kind", NAME), test.whole("delay", 0L..600_000L)?.toInt(), test.words("address", NAME), test.words("udp", NAME).orEmpty(), test.flag("udpWorks"), test.words("problem"))
    }
    // A server takes out every member that's named like a password, so only these two say whether its proxy's is saved.
    val isSaved = m.flag("savedLogin")
    val isUnreadable = m.flag("loginUnreadable")
    return RouteState(
      lines = lines, ways = ways, groups = groups, interfaces = m.objects("interfaces", NETWORKS).mapNotNull(::network),
      candidates = m.objects("candidates", NETWORKS).mapNotNull(::network), vpn = (m["vpn"] as? JsonObject)?.let(::network), vpnProblem = m.words("vpnProblem"),
      waiting = m.words("waiting"), emergency = m.words("emergency"), hasPassword = isSaved, passwordProblem = isUnreadable, savedLogin = isSaved,
      loginUnreadable = isUnreadable, isTesting = m.flag("isTesting"), proxyProblems = m.texts("proxyProblems", GROUPS, LINE), outsideVPN = m.texts("outsideVPN", KINDS, NAME),
      report = report,
    )
  }

  /** The server's route from its settings, which a server never sends with a password: the proxy's stays in its encrypted store. */
  fun routeRules(settings: JsonElement?): RouteRules {
    val route = (settings as? JsonObject)?.get("route") as? JsonObject ?: return RouteRules()
    return runCatching { EngineClient.json.decodeFromJsonElement(RouteRules.serializer(), route) }.getOrNull() ?: RouteRules()
  }

  /** The `backups` state: what's under way with how far it got, and the automatic copies, which stay on the server. */
  fun backups(value: JsonElement?): BackupState? {
    val m = value as? JsonObject ?: return null
    val work = (m["work"] as? JsonObject)?.let { part ->
      val kind = part.words("kind", NAME)?.takeIf { it in WORK } ?: return@let null
      BackupWork(kind, part.words("stage", NAME), part.whole("done", 0L..MOST_COUNT)?.toInt(), part.whole("total", 0L..MOST_COUNT)?.toInt(), part.words("item", NAME))
    }
    val copies = m.objects("copies", COPIES).mapNotNull { copy ->
      val path = copy.words("path", PATH)?.takeIf { it.startsWith("/") && '\u0000' !in it } ?: return@mapNotNull null
      BackupCopy(path, copy.seconds("date") ?: 0.0, copy.whole("size", 0L..Long.MAX_VALUE) ?: 0L)
    }
    // As for the proxy, the member that says whether the copies have a password arrives under another name.
    val isEncrypted = m.flag("automaticCopiesEncrypted")
    return BackupState(
      work = work, copies = copies, automaticProblem = m.words("automaticProblem"), waitsForRestart = m.flag("waitsForRestart"), hasAutomaticPassword = isEncrypted,
      automaticCopiesEncrypted = isEncrypted, folder = m.words("folder", PATH).orEmpty(),
    )
  }

  /** The `watchedFolders` state: what each of the server's folders did, by its ID, and the names of the folders it makes inside them. */
  fun watched(value: JsonElement?): WatchState? {
    val m = value as? JsonObject ?: return null
    val folders = (m["folders"] as? JsonObject).orEmpty().entries.asSequence().take(WatchedFolderSettings.MAXIMUM).mapNotNull { (id, item) ->
      val status = item as? JsonObject ?: return@mapNotNull null
      val key = id.takeIf { it.length in 1..NAME && it.none(Char::isISOControl) } ?: return@mapNotNull null
      key to WatchStatus(
        lastLook = status.seconds("lastLook"), problem = status.words("problem"), waiting = status.whole("waiting", 0L..MOST_COUNT)?.toInt() ?: 0,
        added = status.whole("added", 0L..MOST_COUNT)?.toInt() ?: 0, recent = status.texts("recent", LISTED, NAME),
        setAside = status.objects("setAside", LISTED).mapNotNull { aside -> aside.words("name", NAME)?.let { WatchAside(it, aside.words("reason").orEmpty()) } },
        failures = status.texts("failures", LISTED, LINE),
      )
    }.toMap()
    val usual = WatchState()
    return WatchState(folders, m.words("addedFolder", NAME) ?: usual.addedFolder, m.words("notAddedFolder", NAME) ?: usual.notAddedFolder)
  }

  /** The same, in the bridge's form that the stores read, or null. */
  fun backupsText(value: JsonElement?): String? = backups(value)?.let { EngineClient.json.encodeToString(BackupState.serializer(), it) }

  fun watchedText(value: JsonElement?): String? = watched(value)?.let { EngineClient.json.encodeToString(WatchState.serializer(), it) }
}
