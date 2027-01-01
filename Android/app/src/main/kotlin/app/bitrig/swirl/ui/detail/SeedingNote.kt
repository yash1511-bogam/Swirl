package app.bitrig.swirl.ui.detail

import androidx.compose.material3.MaterialTheme
import androidx.compose.material3.Text
import androidx.compose.runtime.Composable
import androidx.compose.ui.Modifier
import androidx.compose.ui.res.stringResource
import app.bitrig.swirl.R
import app.bitrig.swirl.engine.Peer
import app.bitrig.swirl.engine.Torrent

/** Whether there's anything for `SeedingNote` to say. */
internal fun hasSeedingNote(torrent: Torrent, peers: List<Peer>) = torrent.isSuperSeeding || peers.any { it.isPartialSeed }

/** Partial seeds (BEP 21) and super seeding (BEP 16) beside the count of peers and seeds. */
@Composable
internal fun SeedingNote(torrent: Torrent, peers: List<Peer>, modifier: Modifier = Modifier) {
  val partial = peers.count { it.isPartialSeed }
  val parts = listOfNotNull(
    if (partial > 0) stringResource(R.string.partial_seeds_count, partial) else null,
    if (torrent.isSuperSeeding) stringResource(R.string.super_seeding_now) else null)
  if (parts.isEmpty()) return
  Text(parts.joinToString(" · "), modifier, MaterialTheme.colorScheme.onSurfaceVariant, style = MaterialTheme.typography.bodySmall)
}
