package app.bitrig.swirl.player

import androidx.annotation.OptIn
import androidx.compose.foundation.Image
import androidx.compose.foundation.background
import androidx.compose.foundation.layout.Arrangement
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.layout.widthIn
import androidx.compose.foundation.shape.RoundedCornerShape
import androidx.compose.material3.MaterialTheme
import androidx.compose.material3.Text
import androidx.compose.runtime.Composable
import androidx.compose.runtime.DisposableEffect
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.remember
import androidx.compose.runtime.setValue
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.graphics.Color
import androidx.compose.ui.graphics.asImageBitmap
import androidx.compose.ui.text.style.TextAlign
import androidx.compose.ui.unit.dp
import androidx.media3.common.C
import androidx.media3.common.Player
import androidx.media3.common.TrackSelectionOverride
import androidx.media3.common.Tracks
import androidx.media3.common.text.Cue
import androidx.media3.common.text.CueGroup
import androidx.media3.common.util.UnstableApi

/** The film's subtitles that can be shown. */
@OptIn(UnstableApi::class)
internal fun Player.subtitles(): List<Tracks.Group> = currentTracks.groups.filter { it.type == C.TRACK_TYPE_TEXT && it.isSupported }

/** Shows these subtitles, or none. */
internal fun Player.show(subtitles: Tracks.Group?) {
  trackSelectionParameters = trackSelectionParameters.buildUpon().setTrackTypeDisabled(C.TRACK_TYPE_TEXT, subtitles == null)
    .clearOverridesOfType(C.TRACK_TYPE_TEXT).apply { if (subtitles != null) setOverrideForType(TrackSelectionOverride(subtitles.mediaTrackGroup, 0)) }.build()
}

/** What's being said, at the bottom of the film. */
@Composable
internal fun Subtitles(player: Player, modifier: Modifier = Modifier) {
  var cues by remember(player) { mutableStateOf(player.currentCues.cues.toList()) }
  DisposableEffect(player) {
    val listener = object : Player.Listener {
      override fun onCues(group: CueGroup) { cues = group.cues.toList() }
    }
    player.addListener(listener)
    onDispose { player.removeListener(listener) }
  }
  if (cues.isEmpty()) return
  Column(modifier.fillMaxWidth().padding(horizontal = 24.dp, vertical = 28.dp), Arrangement.spacedBy(4.dp), Alignment.CenterHorizontally) { cues.forEach { Line(it) } }
}

@Composable
private fun Line(cue: Cue) {
  // Discs have pictures of the words instead.
  cue.bitmap?.let { return Image(remember(it) { it.asImageBitmap() }, null, Modifier.widthIn(max = 640.dp)) }
  val text = cue.text?.toString()?.trim().orEmpty()
  if (text.isEmpty()) return
  Text(
    text, Modifier.background(Color.Black.copy(alpha = 0.55f), RoundedCornerShape(8.dp)).padding(horizontal = 10.dp, vertical = 4.dp), Color.White, textAlign = TextAlign.Center,
    style = MaterialTheme.typography.titleMedium)
}
