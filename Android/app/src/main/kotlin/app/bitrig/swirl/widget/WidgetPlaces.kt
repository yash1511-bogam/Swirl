package app.bitrig.swirl.widget

import android.app.Activity
import android.app.AlertDialog
import android.appwidget.AppWidgetManager
import android.content.Context
import android.content.Intent
import android.content.res.Configuration
import android.os.Bundle
import android.widget.Toast
import androidx.core.content.edit
import app.bitrig.swirl.R
import app.bitrig.swirl.engine.EngineClient
import app.bitrig.swirl.engine.MediaList
import app.bitrig.swirl.engine.SessionUpdate
import app.bitrig.swirl.engine.remote.RemoteException
import app.bitrig.swirl.engine.remote.RemoteRight
import app.bitrig.swirl.engine.remote.RemoteStatus
import app.bitrig.swirl.service.Command
import app.bitrig.swirl.store.Swirl
import app.bitrig.swirl.store.Transfers
import app.bitrig.swirl.system.Languages
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.launch
import kotlinx.coroutines.withContext
import kotlinx.serialization.json.JsonArray
import kotlinx.serialization.json.JsonElement
import kotlinx.serialization.json.JsonObject
import kotlinx.serialization.json.JsonPrimitive
import kotlinx.serialization.json.booleanOrNull

/**
 * Whose transfers each widget shows: what Swirl shows, this phone, or a paired server, chosen when it's added or in its settings
 * (WidgetSetupActivity). Only the server that's shown is connected, so only its summary is current. The others keep the one they had when
 * they were shown last, marked with when that was: watching every server would cost data that nobody asked to spend.
 */
object WidgetPlaces {
  const val SHOWN = "shown"
  const val DEVICE = "device"
  /** This phone's own summary is read from its engine's states while a server is shown, at most this often. */
  private const val DEVICE_PAUSE = 10_000L
  private var lastDevice = 0L

  private fun file(context: Context) = context.getSharedPreferences("widgets", Context.MODE_PRIVATE)

  fun place(context: Context, widget: Int): String = file(context).getString("place.$widget", null) ?: SHOWN

  fun choose(context: Context, widget: Int, place: String) = file(context).edit { putString("place.$widget", place) }

  /** Forgets what widgets that were removed had chosen. */
  fun removed(context: Context, widgets: IntArray) = file(context).edit { widgets.forEach { remove("place.$it") } }

  /** Nothing of a server stays once it isn't paired any more. Widgets that showed it say so. */
  fun forget(context: Context, server: String) = file(context).edit { remove("summary.$server") }

  private fun stored(context: Context, key: String): WidgetState? =
    file(context).getString(key, null)?.let { runCatching { EngineClient.json.decodeFromString(WidgetState.serializer(), it) }.getOrNull() }

  private fun write(context: Context, key: String, state: WidgetState) =
    file(context).edit { putString(key, EngineClient.json.encodeToString(WidgetState.serializer(), state)) }

  /** What's shown, with the server it's about and how current that is. */
  fun labelled(swirl: Swirl, state: WidgetState): WidgetState {
    val id = swirl.remote.chosen.value ?: return state
    val server = swirl.remote.server(id) ?: return state
    val connection = swirl.remote.states.value[id]
    val labelled = state.copy(place = id, server = server.name, rights = server.rights.name)
    val isCurrent = connection != null && connection.status == RemoteStatus.Connected && connection.isFresh
    return if (isCurrent) labelled else labelled.copy(asOf = connection?.savedAt ?: state.updated).old()
  }

  /** Keeps the summary of what's shown for the widgets set to that place, and this phone's own while a server is shown. */
  fun publish(context: Context, swirl: Swirl, shown: WidgetState) {
    val chosen = swirl.remote.chosen.value
    if (chosen == null) return write(context, "summary.$DEVICE", shown)
    write(context, "summary.$chosen", shown)
    val now = System.currentTimeMillis()
    if (now - lastDevice < DEVICE_PAUSE) return
    lastDevice = now
    device(swirl)?.let { write(context, "summary.$DEVICE", it) }
  }

  /** What a widget set to that place shows. */
  fun read(context: Context, place: String): WidgetState? {
    val swirl = Swirl.get(context)
    swirl.remote.load()
    val chosen = swirl.remote.chosen.value
    return when (place) {
      SHOWN -> Widgets.read(context)
      DEVICE -> if (chosen == null) Widgets.read(context) else stored(context, "summary.$DEVICE")
      else -> {
        val server = swirl.remote.server(place) ?: return WidgetState(isGone = true)
        val kept = (if (place == chosen) Widgets.read(context) else stored(context, "summary.$place")) ?: return null
        // This phone's rights there as they are now, whatever they were then.
        val labelled = kept.copy(place = place, server = server.name, rights = server.rights.name)
        if (place == chosen && labelled.asOf == null) labelled else labelled.old()
      }
    }
  }

  /** This phone's own transfers, from what its engine last sent, while the screens show a server's. */
  private fun device(swirl: Swirl): WidgetState? {
    val update = swirl.remote.localState("update")?.let { runCatching { EngineClient.json.decodeFromString(SessionUpdate.serializer(), it) }.getOrNull() } ?: return null
    val media = swirl.remote.localState("media")?.let { runCatching { EngineClient.json.decodeFromString(MediaList.serializer(), it) }.getOrNull() }?.items.orEmpty()
    val settings = swirl.remote.localState("settings")?.let { runCatching { EngineClient.json.parseToJsonElement(it) as? JsonObject }.getOrNull() }
    val isSlow = (settings?.get("alternativeSpeedsEnabled") as? JsonPrimitive)?.booleanOrNull == true
    return Widgets.state(Transfers(update.torrents, update.statistics, update.labels, update.trackers, true), media, isSlow, swirl.settings.values.widgetsIncludeCompleted)
  }

  /** A server's transfers as one connection of its own found them. */
  private fun summary(swirl: Swirl, update: JsonElement?, media: JsonElement?): WidgetState? {
    val list = update?.let { runCatching { EngineClient.json.decodeFromJsonElement(SessionUpdate.serializer(), it) }.getOrNull() } ?: return null
    val items = media?.let { runCatching { EngineClient.json.decodeFromJsonElement(MediaList.serializer(), it) }.getOrNull() }?.items.orEmpty()
    return Widgets.state(Transfers(list.torrents, list.statistics, list.labels, list.trackers, true), items, list.statistics.alternativeSpeedsActive, swirl.settings.values.widgetsIncludeCompleted)
  }

  /**
   * Does a widget's or notification's command where it was meant: the place it showed, rather than whatever the screens show by the time
   * it's pressed. False when that's the usual way, through the screens' engine.
   */
  suspend fun perform(context: Context, swirl: Swirl, command: Command, id: String?, place: String?): Boolean {
    // Which server the screens show is known once the list is read, which a command that started the app can come before.
    withContext(Dispatchers.IO) { swirl.remote.load() }
    val target = elsewhere(place, swirl.remote.chosen.value) ?: return false
    val isSlow = read(context, target)?.isSlow == true
    val ids = listOfNotNull(id)
    val (method, arguments) = when (command) {
      Command.PauseAll -> "torrent.pauseAll" to JsonObject(emptyMap())
      Command.ResumeAll -> "torrent.resumeAll" to JsonObject(emptyMap())
      Command.ToggleSlow -> "settings.set" to JsonObject(mapOf("alternativeSpeedsEnabled" to JsonPrimitive(!isSlow)))
      Command.Pause -> "torrent.pause" to JsonObject(mapOf("ids" to JsonArray(ids.map { JsonPrimitive(it) })))
      Command.Resume -> "torrent.resume" to JsonObject(mapOf("ids" to JsonArray(ids.map { JsonPrimitive(it) })))
      Command.PauseMedia -> "media.pause" to JsonObject(mapOf("id" to JsonPrimitive(id.orEmpty())))
      Command.ResumeMedia -> "media.retry" to JsonObject(mapOf("id" to JsonPrimitive(id.orEmpty())))
    }
    if (target == DEVICE) {
      swirl.withEngine("command") { withContext(Dispatchers.IO) { remote.callHere(method, arguments.toString()) } }
      return true
    }
    val server = swirl.remote.server(target) ?: return true
    try {
      val engine = swirl.remote.order(target, method, arguments)
      // What it has afterwards, as of now: the connection ends with the command.
      summary(swirl, engine.state("update"), engine.state("media"))?.let {
        write(context, "summary.$target", it.copy(place = target, server = server.name, rights = server.rights.name, asOf = System.currentTimeMillis()).old())
      }
    } catch (e: RemoteException) {
      val words = Languages.wrap(context)
      withContext(Dispatchers.Main) { Toast.makeText(context, e.words(words, server.name), Toast.LENGTH_LONG).show() }
    }
    return true
  }

  /**
   * Where a command for that place has to go by itself while the screens show `chosen`, a server or null for this phone: this phone's own
   * engine (DEVICE) or a paired server. Null when that's the place the screens show, whose engine it goes through.
   */
  internal fun elsewhere(place: String?, chosen: String?): String? = place?.takeIf { it != SHOWN && it != (chosen ?: DEVICE) }

  /** The places a widget can show, with their names: what Swirl shows, this phone, and every paired server. */
  fun choices(context: Context): List<Pair<String, String>> {
    val swirl = Swirl.get(context)
    swirl.remote.load()
    val words = Languages.wrap(context)
    return listOf(SHOWN to words.getString(R.string.widget_shown_in_swirl), DEVICE to words.getString(R.string.this_device)) +
      swirl.remote.servers.value.map { it.id to it.name }
  }

  /** Whether this phone may do that there, which is the server's to say. Always yes for this phone. */
  fun allows(rights: String?, needs: RemoteRight): Boolean = rights == null || (RemoteRight.entries.firstOrNull { it.name == rights } ?: RemoteRight.look) >= needs
}

/**
 * Asks whose transfers a widget shows, when it's added and from its settings later. Android's own list, which speaks with TalkBack and
 * follows the size of text, over whatever is behind it.
 */
class WidgetSetupActivity : Activity() {
  override fun onCreate(savedInstanceState: Bundle?) {
    super.onCreate(savedInstanceState)
    val widget = intent?.extras?.getInt(AppWidgetManager.EXTRA_APPWIDGET_ID, AppWidgetManager.INVALID_APPWIDGET_ID) ?: AppWidgetManager.INVALID_APPWIDGET_ID
    // Without one, there's nothing to set up. Android keeps a widget that wasn't confirmed, since its setup is optional.
    setResult(RESULT_CANCELED, Intent().putExtra(AppWidgetManager.EXTRA_APPWIDGET_ID, widget))
    if (widget == AppWidgetManager.INVALID_APPWIDGET_ID) return finish()
    val words = Languages.wrap(this)
    val choices = WidgetPlaces.choices(this)
    val chosen = choices.indexOfFirst { it.first == WidgetPlaces.place(this, widget) }.coerceAtLeast(0)
    // The system's own look, light or dark as the phone is, whatever is behind it.
    val isDark = resources.configuration.uiMode and Configuration.UI_MODE_NIGHT_MASK == Configuration.UI_MODE_NIGHT_YES
    AlertDialog.Builder(this, if (isDark) android.R.style.Theme_DeviceDefault_Dialog_Alert else android.R.style.Theme_DeviceDefault_Light_Dialog_Alert)
      .setTitle(words.getString(R.string.widget_show_title))
      .setSingleChoiceItems(choices.map { it.second }.toTypedArray(), chosen) { dialog, index ->
        WidgetPlaces.choose(this, widget, choices[index].first)
        setResult(RESULT_OK, Intent().putExtra(AppWidgetManager.EXTRA_APPWIDGET_ID, widget))
        dialog.dismiss()
      }
      .setNegativeButton(words.getString(R.string.cancel)) { dialog, _ -> dialog.cancel() }
      .setOnDismissListener {
        val swirl = Swirl.get(this)
        swirl.scope.launch { Widgets.refresh(applicationContext) }
        finish()
      }
      .show()
  }
}
