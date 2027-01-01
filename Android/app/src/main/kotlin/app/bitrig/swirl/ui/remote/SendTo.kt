package app.bitrig.swirl.ui.remote

import androidx.compose.material3.Icon
import androidx.compose.material3.Text
import androidx.compose.runtime.Composable
import androidx.compose.runtime.getValue
import androidx.compose.ui.res.painterResource
import androidx.compose.ui.res.stringResource
import androidx.lifecycle.compose.collectAsStateWithLifecycle
import androidx.lifecycle.viewModelScope
import app.bitrig.swirl.R
import app.bitrig.swirl.engine.Details
import app.bitrig.swirl.engine.EngineClient
import app.bitrig.swirl.engine.Torrent
import app.bitrig.swirl.engine.remote.Outgoing
import app.bitrig.swirl.engine.remote.RemoteException
import app.bitrig.swirl.engine.remote.RemoteRight
import app.bitrig.swirl.store.Problem
import app.bitrig.swirl.ui.AppModel
import app.bitrig.swirl.ui.parts.DropdownMenuItem
import kotlinx.coroutines.CancellationException
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.launch
import kotlinx.coroutines.withContext
import kotlinx.serialization.json.JsonElement
import kotlinx.serialization.json.JsonObject
import kotlinx.serialization.json.JsonPrimitive
import kotlinx.serialization.json.contentOrNull

/**
 * "Send to …" in a transfer's menu, for every paired server that this device may add to: the server gets the torrent file with its
 * trackers where this phone has it, otherwise the magnet link, with how it runs here, and this phone stays a peer for it until the server has
 * the data (RemoteControl.send). Only while this device is shown.
 */
@Composable
fun SendToServers(app: AppModel, ids: Set<String>, close: () -> Unit) {
  val remote = app.swirl.remote
  val servers by remote.servers.collectAsStateWithLifecycle()
  val chosen by remote.chosen.collectAsStateWithLifecycle()
  if (chosen != null) return
  servers.filter { it.rights >= RemoteRight.add }.forEach { server ->
    DropdownMenuItem({ Text(stringResource(R.string.remote_send_to, server.name)) }, {
      close()
      app.sendToServer(server.id, server.name, ids)
    }, leadingIcon = { Icon(painterResource(R.drawable.ic_connection), null) })
  }
}

/** Hands this phone's transfers to a server that isn't shown, and says how it went: what arrived, and what the server said about the rest. */
fun AppModel.sendToServer(id: String, name: String, ids: Set<String>) {
  val torrents = swirl.transfers.state.value.torrents.filter { it.id in ids }
  if (torrents.isEmpty()) return
  viewModelScope.launch {
    try {
      val outgoing = withContext(Dispatchers.IO) { torrents.map { outgoing(it) } }
      val sent = swirl.remote.send(id, outgoing)
      if (sent.any { it.there != null }) news.tryEmit(localized.getString(R.string.remote_sent_to, name))
      sent.firstNotNullOfOrNull { it.problem }?.let { problem -> swirl.stores.report(Problem(null, problem.words(localized, name), name)) }
    } catch (e: CancellationException) {
      throw e
    } catch (e: RemoteException) {
      swirl.stores.report(Problem(null, e.words(localized, name), name))
    } catch (e: Exception) {
      swirl.stores.report(Problem(null, e.localizedMessage ?: e.toString(), name))
    }
  }
}

/**
 * What this phone has of a transfer, asked of its own engine whatever the screens show by now: the priorities of its files, and its torrent
 * file where it has one small enough for a message. Blocks.
 */
private fun AppModel.outgoing(torrent: Torrent): Outgoing {
  val details = here("torrent.details", "id" to torrent.id)?.let { runCatching { EngineClient.json.decodeFromJsonElement(Details.serializer(), it) }.getOrNull() }
  // An engine that can't give it, or one that's too large, sends the link instead.
  val file = (here("torrent.file", "id" to torrent.id, "largest" to Outgoing.LARGEST_FILE) as? JsonObject)?.get("base64")
    ?.let { (it as? JsonPrimitive)?.takeIf { value -> value.isString }?.contentOrNull }?.takeIf { it.length <= (Outgoing.LARGEST_FILE / 3 + 1) * 4 }
  return Outgoing.of(torrent, details?.files.orEmpty(), file)
}

/** One call to this phone's own engine, and what it answered, or null when it couldn't. */
private fun AppModel.here(method: String, vararg arguments: Pair<String, Any?>): JsonElement? {
  val answer = swirl.remote.callHere(method, EngineClient.json(*arguments).toString()) ?: return null
  return (runCatching { EngineClient.json.parseToJsonElement(answer) }.getOrNull() as? JsonObject)?.get("ok")
}
