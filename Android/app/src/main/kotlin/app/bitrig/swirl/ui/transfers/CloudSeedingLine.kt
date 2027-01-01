package app.bitrig.swirl.ui.transfers

import android.content.res.Resources
import androidx.compose.foundation.layout.Arrangement
import androidx.compose.foundation.layout.Row
import androidx.compose.foundation.layout.size
import androidx.compose.material3.Icon
import androidx.compose.material3.MaterialTheme
import androidx.compose.material3.Text
import androidx.compose.runtime.Composable
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.res.painterResource
import androidx.compose.ui.res.stringResource
import androidx.compose.ui.semantics.clearAndSetSemantics
import androidx.compose.ui.semantics.contentDescription
import androidx.compose.ui.text.style.TextOverflow
import androidx.compose.ui.unit.dp
import app.bitrig.swirl.R
import app.bitrig.swirl.engine.CloudSeedingStatus
import app.bitrig.swirl.engine.Torrent
import app.bitrig.swirl.system.Format

/**
 * What a transfer to the cloud shares with others, on its card: why it shares less than it could. Its status says when it
 * seeds from the cloud and how much of the month's limit is used, and its details say everything.
 */
@Composable
fun CloudSeedingLine(status: CloudSeedingStatus, modifier: Modifier = Modifier) {
  val summary = cloudSeedingSummary(status) ?: return
  val label = stringResource(R.string.sharing_from_cloud)
  Row(modifier.clearAndSetSemantics { contentDescription = "$label, $summary" }, Arrangement.spacedBy(4.dp), Alignment.CenterVertically) {
    Icon(painterResource(if (status.notice == null) R.drawable.ic_cloud else R.drawable.ic_cloud_off), null, Modifier.size(14.dp), MaterialTheme.colorScheme.onSurfaceVariant)
    Text(
      summary, color = MaterialTheme.colorScheme.onSurfaceVariant, style = MaterialTheme.typography.bodySmall.copy(fontFeatureSettings = "tnum"), maxLines = 3,
      overflow = TextOverflow.Ellipsis)
  }
}

/** Null while there's nothing to say: it doesn't seed from the cloud, and nothing went wrong. */
@Composable
fun cloudSeedingSummary(status: CloudSeedingStatus): String? {
  status.notice?.let { return it }
  if (!status.isOn) return null
  val limit = status.monthlyLimit
  val month = when {
    limit != null -> stringResource(R.string.read_this_month_of, Format.bytes(status.readThisMonth), Format.bytes(limit))
    status.readThisMonth > 0 -> stringResource(R.string.read_this_month, Format.bytes(status.readThisMonth))
    else -> null
  }
  return listOfNotNull(stringResource(R.string.seeds_from_cloud), month).joinToString(" · ")
}

/** Everything about it in one line, for the details. */
@Composable
fun cloudSeedingDetails(status: CloudSeedingStatus): String =
  listOf(stringResource(R.string.pieces_offered, status.offered, status.pieces), cloudSeedingSummary(status) ?: stringResource(R.string.cloud_seeding_off))
    .joinToString(" · ")

/** The status of a transfer that seeds from the cloud, for its card. */
fun Torrent.cloudSeedingStatus(resources: Resources): String {
  val seeding = resources.getQuantityString(R.plurals.seeding_from_cloud_to, connectedPeers, connectedPeers)
  return listOfNotNull(seeding, cloudSeeding?.let { cloudMonth(it, resources) }).joinToString(" · ")
}

/** How much was read from its connection this month, and of how much, if there's a limit. */
private fun cloudMonth(status: CloudSeedingStatus, resources: Resources): String? {
  val limit = status.monthlyLimit
  return when {
    limit != null -> resources.getString(R.string.read_this_month_of, Format.bytes(status.readThisMonth), Format.bytes(limit))
    status.readThisMonth > 0 -> resources.getString(R.string.read_this_month, Format.bytes(status.readThisMonth))
    else -> null
  }
}
