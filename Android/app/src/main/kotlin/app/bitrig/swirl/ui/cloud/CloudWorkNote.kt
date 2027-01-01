package app.bitrig.swirl.ui.cloud

import androidx.compose.foundation.layout.Arrangement
import androidx.compose.foundation.layout.Row
import androidx.compose.foundation.layout.size
import androidx.compose.material3.Icon
import androidx.compose.material3.MaterialTheme
import androidx.compose.material3.Text
import androidx.compose.runtime.Composable
import androidx.compose.ui.Modifier
import androidx.compose.ui.res.painterResource
import androidx.compose.ui.res.stringResource
import androidx.compose.ui.unit.dp
import app.bitrig.swirl.R
import app.bitrig.swirl.ui.theme.isMaterial

/**
 * What a transfer to the cloud really costs, said where the services are chosen: this device does all the work, so the
 * upload sets the pace, and nothing of it goes to other people. It looks like the note about keys beside it.
 */
@Composable
fun CloudWorkNote(modifier: Modifier = Modifier) {
  val isMaterial = isMaterial
  Row(modifier, Arrangement.spacedBy(if (isMaterial) 12.dp else 8.dp)) {
    Icon(painterResource(R.drawable.ic_info), null, Modifier.size(if (isMaterial) 20.dp else 18.dp), MaterialTheme.colorScheme.onSurfaceVariant)
    Text(
      stringResource(R.string.cloud_work_note), color = MaterialTheme.colorScheme.onSurfaceVariant,
      style = if (isMaterial) MaterialTheme.typography.bodyMedium else MaterialTheme.typography.bodySmall)
  }
}
