package app.bitrig.swirl.player

import android.content.Intent
import android.net.Uri
import androidx.core.net.toUri
import app.bitrig.swirl.engine.CloudLocation
import app.bitrig.swirl.engine.EngineClient
import app.bitrig.swirl.store.PlayAddress
import app.bitrig.swirl.store.Swirl
import kotlinx.serialization.Serializable
import java.io.File

/** Something to play, which may still be arriving. */
@Serializable
data class PlayRequest(val name: String, val torrent: String? = null, val index: Int = 0, val media: String? = null, val cloud: CloudLocation? = null) {
  fun write(intent: Intent): Intent = intent.putExtra("request", EngineClient.json.encodeToString(serializer(), this))

  /** Where it can be played from right now. */
  suspend fun address(swirl: Swirl): PlayAddress? = when {
    torrent != null -> swirl.transfers.streamUrl(torrent, index)?.let { PlayAddress(it) }
    media != null -> swirl.media.playUrl(media)
    cloud != null -> swirl.cloud.playUrl(cloud)
    else -> null
  }

  companion object {
    fun torrent(id: String, index: Int, name: String) = PlayRequest(name, id, index)
    fun media(id: String, name: String) = PlayRequest(name, media = id)
    fun cloud(place: CloudLocation, name: String) = PlayRequest(name, cloud = place)

    fun read(intent: Intent): PlayRequest? =
      intent.getStringExtra("request")?.let { runCatching { EngineClient.json.decodeFromString(serializer(), it) }.getOrNull() }
  }
}

/** Finished files come as a path, and everything else as an address. */
fun PlayAddress.uri(): Uri = if (url.startsWith("/")) Uri.fromFile(File(url)) else url.toUri()
