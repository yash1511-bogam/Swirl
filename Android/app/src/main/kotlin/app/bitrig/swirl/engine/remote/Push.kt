package app.bitrig.swirl.engine.remote

import android.content.Context
import app.bitrig.swirl.BuildConfig
import app.bitrig.swirl.store.Swirl
import kotlinx.coroutines.launch
import kotlinx.serialization.json.JsonArray
import kotlinx.serialization.json.JsonElement
import kotlinx.serialization.json.JsonObject
import kotlinx.serialization.json.JsonPrimitive
import kotlinx.serialization.json.doubleOrNull

/**
 * Notifications from a server while Swirl is closed. Phones only allow that through Apple's and Google's services, which only take
 * messages from the app's publisher, so it needs a service of the owner's and is off in this build: `REMOTE_PUSH`,
 * which `-Pswirl.remotePush=true` turns on once there's a service and its receiver. A push carries nothing but which server has news,
 * never names; the app then asks that server itself and compares with what it last knew. While Swirl runs, events tell it directly.
 */
object RemotePush {
  /** All a push may say: the beginning of a server's fingerprint, in hexadecimal. */
  fun serverOf(data: Map<String, String>): String? =
    data["server"]?.lowercase()?.takeIf { it.length in 16..64 && it.all { c -> c in '0'..'9' || c in 'a'..'f' } }

  /** For the push service's receiver, whatever it is. */
  fun received(context: Context, data: Map<String, String>) {
    if (!BuildConfig.REMOTE_PUSH) return
    val prefix = serverOf(data) ?: return
    val swirl = Swirl.get(context)
    swirl.scope.launch { swirl.withEngine("push") { remote.catchUp(prefix) } }
  }

  /** Transfers that finished between two values of the `update` state: by id, with their names. */
  fun finished(before: JsonElement?, after: JsonElement): List<Pair<String, String>> {
    fun torrents(state: JsonElement?) = ((state as? JsonObject)?.get("torrents") as? JsonArray).orEmpty().mapNotNull { it as? JsonObject }
    val wasDone = torrents(before).mapNotNull { torrent -> torrent.text("id")?.takeIf { isDone(torrent) } }.toSet()
    val known = torrents(before).mapNotNull { it.text("id") }.toSet()
    return torrents(after).filter { torrent -> isDone(torrent) && torrent.text("id").let { it != null && it in known && it !in wasDone } }
      .map { it.text("id").orEmpty() to it.text("name").orEmpty() }
  }

  private fun isDone(torrent: JsonObject) = ((torrent["progress"] as? JsonPrimitive)?.doubleOrNull ?: 0.0) >= 1.0
}
