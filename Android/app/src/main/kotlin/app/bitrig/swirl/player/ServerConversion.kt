package app.bitrig.swirl.player

import androidx.annotation.OptIn
import androidx.compose.foundation.layout.Arrangement
import androidx.compose.foundation.layout.Box
import androidx.compose.foundation.layout.FlowRow
import androidx.compose.material3.DropdownMenu
import androidx.compose.material3.DropdownMenuItem
import androidx.compose.material3.FilterChip
import androidx.compose.material3.Icon
import androidx.compose.material3.Text
import androidx.compose.runtime.Composable
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.remember
import androidx.compose.runtime.saveable.rememberSaveable
import androidx.compose.runtime.setValue
import androidx.compose.runtime.staticCompositionLocalOf
import androidx.compose.ui.Modifier
import androidx.compose.ui.res.painterResource
import androidx.compose.ui.res.stringResource
import androidx.compose.ui.semantics.Role
import androidx.compose.ui.semantics.role
import androidx.compose.ui.semantics.semantics
import androidx.compose.ui.unit.dp
import androidx.media3.common.C
import androidx.media3.common.ForwardingPlayer
import androidx.media3.common.Player
import androidx.media3.common.util.UnstableApi
import app.bitrig.swirl.R
import app.bitrig.swirl.store.PlayAddress
import app.bitrig.swirl.store.Swirl
import kotlinx.coroutines.CancellationException
import kotlinx.serialization.json.JsonArray
import kotlinx.serialization.json.JsonObject
import kotlinx.serialization.json.JsonPrimitive
import kotlinx.serialization.json.contentOrNull
import kotlinx.serialization.json.doubleOrNull

/**
 * What the server that's shown converts a file to while it plays (Docs/REMOTE.md, "Converting while it plays"): the qualities it offers
 * (`stream.conversions`), and the same playing method with `convert` and `start`, which answers with a playlist that grows and is read
 * through the connection like any stream (ServerStreams.kt). The player shows the film's own time, and seeking outside what's converted
 * asks the server again from there.
 */
object ServerConversions {
  /** The latest start the server takes, two days. */
  const val LATEST_START = 172_800.0

  /** What the server converts to for this phone: none where it can't, such as without FFmpeg or in an earlier version. */
  suspend fun qualities(swirl: Swirl): List<String> = try {
    val answer = swirl.call("stream.conversions") as? JsonObject
    ((answer?.get("profiles") as? JsonArray) ?: JsonArray(emptyList()))
      .mapNotNull { (it as? JsonPrimitive)?.takeIf { value -> value.isString }?.content }
      .filter { name -> name.length in 1..16 && name.all { it in '0'..'9' || it in 'a'..'z' || it in 'A'..'Z' } }
      .distinct().take(16)
  } catch (e: CancellationException) {
    throw e
  } catch (e: Exception) {
    emptyList()
  }

  /** The usual choice, as on the web page: 720p where there is one, and sound only for music. */
  fun usual(qualities: List<String>, isAudio: Boolean): String? =
    if (isAudio) qualities.firstOrNull { it == "audio" } else qualities.firstOrNull { it == "720p" } ?: qualities.firstOrNull { it != "audio" }
}

/** Where a conversion plays from, its quality, and where in the film it begins and how long the film is, in milliseconds. */
data class ConvertedAddress(val address: PlayAddress, val quality: String, val start: Long, val length: Long?)

/** The same playing method that plays the request as it is, with the server converting it from [from] milliseconds. */
suspend fun PlayRequest.converted(swirl: Swirl, quality: String, from: Long): ConvertedAddress? {
  val start = (from / 1000.0).coerceIn(0.0, ServerConversions.LATEST_START)
  val answer = when {
    torrent != null -> swirl.call("torrent.streamURL", "id" to torrent, "index" to index, "convert" to quality, "start" to start)
    media != null -> swirl.call("media.playURL", "id" to media, "convert" to quality, "start" to start)
    cloud != null -> swirl.call("cloud.playURL", "id" to cloud.account, "path" to cloud.path, "convert" to quality, "start" to start)
    else -> return null
  } as? JsonObject ?: return null
  val url = (answer["url"] as? JsonPrimitive)?.contentOrNull ?: return null
  // Only a stream of the server: anything else wasn't converted.
  if (!ServerStreams.isStream(url)) return null
  val about = answer["conversion"] as? JsonObject
  val began = (about?.get("start") as? JsonPrimitive)?.doubleOrNull?.takeIf { it.isFinite() && it in 0.0..ServerConversions.LATEST_START } ?: start
  val length = (about?.get("length") as? JsonPrimitive)?.doubleOrNull?.takeIf { it.isFinite() && it > 0 && it <= ServerConversions.LATEST_START }
  return ConvertedAddress(PlayAddress(url, (answer["type"] as? JsonPrimitive)?.contentOrNull), quality, (began * 1000).toLong(), length?.let { (it * 1000).toLong() })
}

/**
 * The player as the screens see it while the server converts: the film's own time from where the conversion began, the film's length where
 * the server knows it, and seeking outside what's converted so far starts the server again there ([restart]).
 */
@OptIn(UnstableApi::class)
class ConvertedPlayer(player: Player, private val start: Long, private val length: Long?, private val restart: (Long) -> Unit) : ForwardingPlayer(player) {
  /** How far what's converted reaches, in the stream's own milliseconds. */
  private val reach: Long get() = super.getDuration().takeIf { it != C.TIME_UNSET && it > 0 } ?: super.getBufferedPosition().coerceAtLeast(0)

  override fun getCurrentPosition(): Long = start + super.getCurrentPosition().coerceAtLeast(0)
  override fun getContentPosition(): Long = start + super.getContentPosition().coerceAtLeast(0)
  override fun getBufferedPosition(): Long = start + super.getBufferedPosition().coerceAtLeast(0)
  override fun getContentBufferedPosition(): Long = start + super.getContentBufferedPosition().coerceAtLeast(0)
  override fun getDuration(): Long = length ?: (start + reach)
  override fun getContentDuration(): Long = getDuration()
  override fun isCurrentMediaItemSeekable(): Boolean = true

  override fun seekTo(positionMs: Long) = go(positionMs)
  override fun seekTo(mediaItemIndex: Int, positionMs: Long) = go(positionMs)
  override fun seekBack() = go(currentPosition - seekBackIncrement)
  override fun seekForward() = go(currentPosition + seekForwardIncrement)

  private fun go(film: Long) {
    val target = film.coerceAtLeast(0)
    if (target >= start && target <= start + reach - 1_000) super.seekTo(target - start) else restart(target)
  }
}

/**
 * What the screens offer of the server's conversions: its qualities, the one that plays (null for the file as it is), whether the server is
 * beginning one, and choosing one.
 */
class ConversionChoice(val qualities: List<String>, val playing: String?, val usual: String?, val isStarting: Boolean, val choose: (String?) -> Unit)

/** Given by the player's activity, for both looks of the player. */
val LocalConversion = staticCompositionLocalOf<ConversionChoice?> { null }

@Composable
internal fun qualityName(quality: String?): String = when (quality) {
  null -> stringResource(R.string.quality_original)
  "audio" -> stringResource(R.string.quality_audio)
  else -> quality
}

/** The qualities in a menu, with the file as it is first, behind a button of either look. */
@Composable
internal fun QualityMenu(button: @Composable (label: String, open: () -> Unit) -> Unit) {
  val choice = LocalConversion.current ?: return
  if (choice.qualities.isEmpty()) return
  var isOpen by remember { mutableStateOf(false) }
  Box {
    button(stringResource(R.string.quality)) { isOpen = true }
    DropdownMenu(isOpen, { isOpen = false }) {
      (listOf<String?>(null) + choice.qualities).forEach { quality ->
        DropdownMenuItem(
          { Text(qualityName(quality)) },
          {
            isOpen = false
            if (quality != choice.playing) choice.choose(quality)
          }, trailingIcon = { if (quality == choice.playing) Icon(painterResource(R.drawable.ic_check), stringResource(R.string.on)) })
      }
    }
  }
}

/** Where this phone can't play a file of the server as it is: the qualities to convert to, and the button that starts it. */
@Composable
internal fun ConvertActions(choice: ConversionChoice, button: @Composable (text: String, act: () -> Unit) -> Unit) {
  var chosen by rememberSaveable { mutableStateOf(choice.usual ?: choice.qualities.first()) }
  FlowRow(horizontalArrangement = Arrangement.spacedBy(8.dp)) {
    choice.qualities.forEach { quality ->
      FilterChip(chosen == quality, { chosen = quality }, { Text(qualityName(quality)) }, Modifier.semantics { role = Role.RadioButton })
    }
  }
  button(stringResource(R.string.convert_and_play)) { choice.choose(chosen) }
}
