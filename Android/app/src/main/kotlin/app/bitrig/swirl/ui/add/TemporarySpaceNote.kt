package app.bitrig.swirl.ui.add

import androidx.compose.foundation.layout.Arrangement
import androidx.compose.foundation.layout.Column
import androidx.compose.runtime.Composable
import androidx.compose.ui.unit.dp
import app.bitrig.swirl.engine.TemporarySpace

/**
 * Says before a torrent goes to the cloud that its pieces are too large for memory, so that they wait on this device for a while on
 * their way, and how much room is missing if there isn't enough. Then it can't be added. The words are the engine's.
 */
@Composable
fun TemporarySpaceNote(space: TemporarySpace) {
  Column(verticalArrangement = Arrangement.spacedBy(8.dp)) {
    Note(space.note)
    space.problem?.let { Note(it, isProblem = true) }
  }
}
