package app.bitrig.swirl.ui.transfers

import androidx.compose.foundation.layout.Arrangement
import androidx.compose.foundation.layout.Column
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
import app.bitrig.swirl.engine.SendingProgress
import app.bitrig.swirl.system.Format
import app.bitrig.swirl.ui.parts.Bar
import app.bitrig.swirl.ui.theme.LocalStatusColors

/**
 * The upload half of a transfer to the cloud: how much of it arrived there, how fast it goes, how long it still takes,
 * and when it's tried again if something stopped it. The card's own bar is the download's.
 */
@Composable
fun SendingLine(sending: SendingProgress, modifier: Modifier = Modifier) {
  val summary = sendingSummary(sending)
  val label = stringResource(R.string.upload_to_cloud)
  Column(modifier.clearAndSetSemantics { contentDescription = "$label, $summary" }, verticalArrangement = Arrangement.spacedBy(3.dp)) {
    Bar(sending.progress, LocalStatusColors.current.upload)
    Row(verticalAlignment = Alignment.CenterVertically, horizontalArrangement = Arrangement.spacedBy(4.dp)) {
      Icon(painterResource(if (sending.problem == null) R.drawable.ic_cloud_upload else R.drawable.ic_cloud_off), null, Modifier.size(14.dp), MaterialTheme.colorScheme.onSurfaceVariant)
      Text(
        summary, color = MaterialTheme.colorScheme.onSurfaceVariant, style = MaterialTheme.typography.bodySmall.copy(fontFeatureSettings = "tnum"), maxLines = 2,
        overflow = TextOverflow.Ellipsis)
    }
  }
}

@Composable
fun sendingSummary(sending: SendingProgress): String {
  val parts = mutableListOf(stringResource(R.string.in_the_cloud_amount, Format.percent(sending.progress)))
  if (sending.places > 1) parts += stringResource(R.string.places_count, sending.places)
  if (sending.rate >= 1) parts += "↑ " + Format.rate(sending.rate)
  sending.eta?.let { parts += Format.eta(it) }
  val retryAt = sending.retryAt
  if (sending.problem != null && retryAt != null) parts += stringResource(R.string.next_try_at, Format.time(retryAt))
  else if (sending.pace != null) parts += stringResource(R.string.download_follows_upload)
  return parts.joinToString(" · ")
}
