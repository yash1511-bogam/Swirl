package app.bitrig.swirl.service

import app.bitrig.swirl.engine.Activity
import app.bitrig.swirl.engine.EngineClient
import app.bitrig.swirl.engine.remote.OwnState
import app.bitrig.swirl.engine.remote.RemoteControl
import app.bitrig.swirl.widget.WidgetPlaces
import kotlinx.serialization.DeserializationStrategy
import kotlinx.serialization.Serializable
import kotlinx.serialization.json.JsonElement

/**
 * The place each notice about a transfer is about, and what's true there now: this phone's own transfers, also while a server is
 * shown, or the shown server's. Notices go by their own place's list, whatever the screens show, and so does the notice after "Pause All".
 */
internal object NoticePlaces {
  /** The key in a notice's extras that names its place. Notices from before have none, and are this phone's. */
  const val PLACE = "app.bitrig.swirl.place"

  /** Of a torrent, only what notices need: which it is, what it does, and whether it's finished. */
  @Serializable
  data class TorrentMark(val id: String, val activity: Activity? = null, val isComplete: Boolean = false)

  /** Of a video, a song or a web download, which it is and its state. */
  @Serializable
  data class ItemMark(val id: String, val state: String = "")

  /** An engine's `update`, whose other parts are passed over without being read. */
  @Serializable
  data class Torrents(val torrents: List<TorrentMark> = emptyList())

  /** An engine's `media`. */
  @Serializable
  data class Items(val items: List<ItemMark> = emptyList())

  /** An engine's `web`, which says when its list has loaded. */
  @Serializable
  data class WebItems(val downloads: List<ItemMark> = emptyList(), val hasLoaded: Boolean = false)

  /** Which server an event came from, as EngineSwitch marks it (`ofServer`). */
  @Serializable
  private data class Told(val server: String? = null)

  /** One place's transfers as its notices see them: which are there, and which of them have failed. */
  data class Listing(val ids: Set<String>, val failed: Set<String>)

  /**
   * What tidying goes by (Notifier.tidy): the listing of each place that's known now, by WidgetPlaces.DEVICE or a server's ID, the
   * failures that were over by the last look, by place, and the servers that are paired.
   */
  data class Lists(val places: Map<String, Listing>, val fixed: Map<String, Set<String>> = emptyMap(), val paired: Set<String>)

  /** A notice as tidying sees it: its number, which is its transfer's ID's hash, the place it's about, and whether it tells of a failure. */
  data class Notice(val id: Int, val place: String, val isFailure: Boolean)

  /** A place's listing from what its engine sent of its transfers, video and audio, and web downloads, or null until it has sent all three. */
  fun listing(torrents: Torrents?, media: Items?, web: WebItems?): Listing? {
    // Until the web downloads have loaded, their list says nothing about which are gone.
    if (torrents == null || media == null || web == null || !web.hasLoaded) return null
    val ids = HashSet<String>()
    val failed = HashSet<String>()
    for (torrent in torrents.torrents) {
      ids += torrent.id
      if (torrent.activity == Activity.error) failed += torrent.id
    }
    for (item in media.items + web.downloads) {
      ids += item.id
      if (item.state == "failed") failed += item.id
    }
    return Listing(ids, failed)
  }

  /** Failures that were seen and are over now: the transfer is still there, and has stopped failing since the last look. */
  fun fixed(before: Listing?, now: Listing): Set<String> = before?.failed.orEmpty().filterTo(HashSet()) { it in now.ids && it !in now.failed }

  /**
   * The notices that go: those whose transfer isn't in its own place's list any more, those of a failure that's over there, and those of a
   * server that isn't paired any more. A notice whose place isn't known now stays, such as a server's while another place is shown.
   */
  fun gone(notices: List<Notice>, lists: Lists): List<Notice> {
    val there = lists.places.mapValues { (_, listing) -> listing.ids.mapTo(HashSet()) { it.hashCode() } }
    val over = lists.fixed.mapValues { (_, ids) -> ids.mapTo(HashSet()) { it.hashCode() } }
    return notices.filter { notice ->
      val ids = there[notice.place]
      when {
        notice.place != WidgetPlaces.DEVICE && notice.place !in lists.paired -> true
        ids == null -> false
        else -> notice.id !in ids || notice.isFailure && notice.id in over[notice.place].orEmpty()
      }
    }
  }

  /** Where the notice after "Pause All" counts and resumes: where it was paused, or what the screens show now for a button from before places. */
  fun pausedPlace(place: String, chosen: String?): String = if (place == WidgetPlaces.SHOWN) chosen ?: WidgetPlaces.DEVICE else place

  /** What the notice after "Pause All" counts: torrents that are paused before they're finished. */
  fun isPaused(activity: Activity?, isComplete: Boolean) = activity == Activity.paused && !isComplete

  /** How many of those an engine's `update` has, or null when it couldn't be read. */
  fun pausedIn(update: Torrents?): Int? = update?.torrents?.count { isPaused(it.activity, it.isComplete) }

  /** Reads an engine's `update` text for that. */
  fun torrents(text: String?): Torrents? = text?.let { runCatching { EngineClient.json.decodeFromString(Torrents.serializer(), it) }.getOrNull() }

  /** Reads a state as a server sent it, or as it was kept. */
  fun <T> read(type: DeserializationStrategy<T>, state: JsonElement?): T? = state?.let { runCatching { EngineClient.json.decodeFromJsonElement(type, it) }.getOrNull() }

  /** The server an event came from, or null for this phone's own. */
  fun server(text: String): String? = runCatching { EngineClient.json.decodeFromString(Told.serializer(), text).server }.getOrNull()
}

/**
 * Reads each place's listing for tidying apart from the screens' stores, which still have the place before for a moment after another is
 * chosen: this phone's own as its engine last sent them (EngineSwitch.localState), and the shown server's as they came from it or were
 * kept (EngineSwitch.serverState). Remembers the failures it saw, to tell which are over.
 */
internal class NoticeReader {
  private val ownTorrents = OwnState(NoticePlaces.Torrents.serializer())
  private val ownMedia = OwnState(NoticePlaces.Items.serializer())
  private val ownWeb = OwnState(NoticePlaces.WebItems.serializer())
  private var before = emptyMap<String, NoticePlaces.Listing>()

  /** Takes a moment with many transfers. */
  fun read(remote: RemoteControl): NoticePlaces.Lists {
    val places = HashMap<String, NoticePlaces.Listing>()
    NoticePlaces.listing(ownTorrents.read(remote.localState("update")), ownMedia.read(remote.localState("media")), ownWeb.read(remote.localState("web")))
      ?.let { places[WidgetPlaces.DEVICE] = it }
    remote.chosen.value?.let { id ->
      val torrents = NoticePlaces.read(NoticePlaces.Torrents.serializer(), remote.shownState(id, "update"))
      val media = NoticePlaces.read(NoticePlaces.Items.serializer(), remote.shownState(id, "media"))
      NoticePlaces.listing(torrents, media, NoticePlaces.read(NoticePlaces.WebItems.serializer(), remote.shownState(id, "web")))?.let { places[id] = it }
    }
    val fixed = places.mapValues { (place, now) -> NoticePlaces.fixed(before[place], now) }.filterValues { it.isNotEmpty() }
    before = places
    return NoticePlaces.Lists(places, fixed, remote.servers.value.mapTo(HashSet()) { it.id })
  }

  /** Forgets the failures it saw while there's nothing to tidy: one seen long ago says nothing about the notices that come next. */
  fun forget() {
    before = emptyMap()
  }
}

/** A server's last value of a state: as it came while it's shown, or as it was kept when it was shown last. Blocks, since that's read from a file. */
internal fun RemoteControl.lastState(id: String, topic: String): JsonElement? =
  shownState(id, topic) ?: server(id)?.let { engine(it, isShown = false).apply { load() }.state(topic) }
