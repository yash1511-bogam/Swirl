package app.bitrig.swirl.ui.settings

import androidx.compose.foundation.layout.padding
import androidx.compose.material3.MaterialTheme
import androidx.compose.material3.Text
import androidx.compose.runtime.Composable
import androidx.compose.ui.Modifier
import androidx.compose.ui.res.stringResource
import androidx.compose.ui.unit.dp
import app.bitrig.swirl.R
import app.bitrig.swirl.ui.parts.Group
import app.bitrig.swirl.ui.parts.readable

/**
 * What Android's own backup keeps of Swirl, on the Privacy page. The app's backup rules decide that, and they keep only
 * the simple settings, so there's nothing to switch here as there is on the iPhone: Backup makes a copy of the rest.
 */
@Composable
fun DeviceBackupGroup() {
  Group(Modifier.readable(), stringResource(R.string.device_backups)) {
    row { Text(stringResource(R.string.device_backups_note), Modifier.padding(horizontal = 16.dp, vertical = 12.dp), style = MaterialTheme.typography.bodyMedium) }
  }
}
